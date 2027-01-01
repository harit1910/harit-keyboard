import UIKit

final class KeyButton: UIButton {
    var primary: String = ""
    var secondary: String?
    var normalBackground: UIColor?
    var highlightedBackground: UIColor?
    /// Character inserted on touch-down, so a long-press can
    /// replace exactly it with the secondary symbol.
    var insertedOnTouchDown: String?
    /// Document context captured BEFORE that touch-down insert.
    /// documentContextBeforeInput is a host-provided snapshot
    /// and can lag the insert: at long-press time it may still
    /// show the pre-insert text, so a plain hasSuffix(primary)
    /// guard failed the FIRST long-press (only "p" stayed) and
    /// passed the second (leaving "p?"). Comparing against the
    /// captured base accepts both the stale and fresh snapshot.
    var contextBeforeInsert: String?
    var contextAfterInsert: String?
    /// Edit generation at touch-down; any later document edit
    /// (rollover key, delete, cursor move) invalidates the
    /// pending replace so it can never delete the wrong char.
    var insertGeneration: Int = -1
    var insertTime: Date?
    /// Extra touch area into dead space beside the key (the
    /// half-key spacers beside a / l on the 9-key row were a
    /// dead zone: taps there inserted nothing).
    var extraHitLeft: CGFloat = 0
    var extraHitRight: CGFloat = 0
    // Touch area slightly larger than the drawn key: half the
    // 5pt inter-key spacing on each side, so a tap in the gap
    // between keys still lands on a key instead of nothing.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        // Half the gaps exactly: 5pt horizontal, 9pt vertical.
        // No dead strip, no overlap stealing a neighbour's tap.
        let expanded = CGRect(
            x: -2.5 - extraHitLeft, y: -4.5,
            width: bounds.width + 5 + extraHitLeft + extraHitRight,
            height: bounds.height + 9)
        return expanded.contains(point)
    }
    // Immediate pressed look on touch-down (no character preview).
    // Instant background swap only — no scale animation on keys:
    // smoothness first, and a scaled-down layer also shrinks the
    // effective touch area at the key edges.
    override var isHighlighted: Bool {
        didSet {
            backgroundColor = isHighlighted
                ? (highlightedBackground ?? normalBackground)
                : normalBackground
        }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        // Explicit shadow path: without it Core Animation
        // recomputes the shadow shape from alpha every frame.
        if layer.shadowOpacity > 0 {
            layer.shadowPath = UIBezierPath(
                roundedRect: bounds, cornerRadius: layer.cornerRadius).cgPath
        }
    }
}

/// Row stack whose hit area extends half the row gap above
/// and below, so a tap in the gap between rows reaches the
/// nearest key instead of dying on the stack view frame
/// (KeyButton.point expansion alone never sees gap points).
final class KeyRowStackView: UIStackView {
    var hitExpansionY: CGFloat = 4.5
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: 0, dy: -hitExpansionY).contains(point)
    }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // CRITICAL: parent hit-testing calls this for every row
        // (bottom row first), even for points far above it.
        // Without this guard the nearest-key fallback below
        // returned a bottom-row key for EVERY tap anywhere on
        // the keyboard, so letters could never be typed and
        // ABC/123 toggled on any tap. Only resolve taps that
        // are inside this row (plus half the row gap).
        guard self.point(inside: point, with: event) else { return nil }
        if let hit = super.hitTest(point, with: event), hit !== self,
           hit is UIControl || hit is UIStackView {
            return hit
        }
        // Gap point: nearest key by vertical distance, then x.
        var best: UIView?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for sub in arrangedSubviews where !sub.isHidden
            && (sub is UIControl || sub is UIStackView) {
            let local = convert(point, to: sub)
            if sub.point(inside: local, with: event) {
                // Nested stack (emoji-search letters): let it
                // resolve to its own nearest key.
                return sub.hitTest(local, with: event) ?? sub
            }
            let dy = local.y < 0 ? -local.y
                : (local.y > sub.bounds.height
                    ? local.y - sub.bounds.height : 0)
            let dx = local.x < 0 ? -local.x
                : (local.x > sub.bounds.width
                    ? local.x - sub.bounds.width : 0)
            let distance = dy * 10 + dx
            if distance < bestDistance {
                bestDistance = distance
                best = sub
            }
        }
        if let best, best is UIStackView {
            return best.hitTest(convert(point, to: best),
                                with: event) ?? best
        }
        return best
    }
}

/// Harit Keyboard: Apple-clean design (always-visible number row,
/// small secondary symbols on A/Z rows and U/I/O/P, language
/// button in the bottom row), EN / ગુજરાતી / हिन्दी layouts,
/// spell-check-only suggestion bar,
/// emoji panel, and a clipboard panel (last 20) behind a button.
final class KeyboardViewController: UIInputViewController, UIInputViewAudioFeedback,
    UICollectionViewDataSource, UICollectionViewDelegateFlowLayout,
    UIGestureRecognizerDelegate {

    var enableInputClicksWhenVisible: Bool { true }

    // MARK: State
    private enum ShiftState { case off, on, caps }
    private enum Panel { case keys, symbols, emoji, clipboard, language, settings }
    private var shift: ShiftState = .off
    private var lastShiftTap: Date = .distantPast
    private var panel: Panel = .keys
    private var language: KeyboardLanguage = Shared.selectedLanguage
    private var deleteTimer: Timer?
    /// Bumped on every document edit / cursor move. A pending
    /// long-press replace is valid only while its touch-down
    /// generation is still current (nothing typed in between).
    private var editGeneration = 0
    private var spaceDragMoved = false
    private var spaceCursorConsumed: CGFloat = 0
    /// Generation of the space inserted on touch-down. If the
    /// touch turns into a cursor drag, that space is removed
    /// first — but only while nothing else was typed after it
    /// (rollover letter), so deleteBackward can never eat a
    /// letter instead of the space.
    private var spaceInsertGeneration: Int?
    // Cached settings/theme: Shared.* reads probe the App Group
    // container and defaults suites on EVERY access, which put
    // file-system work on every key press. Refreshed on appear,
    // trait change, and in-keyboard toggle instead.
    private var cachedDark = false
    private var cachedHaptics = false
    private var cachedKeySound = false
    private var cachedAutoCorrect = false
    private let hapticGenerator = UIImpactFeedbackGenerator(style: .light)
    private var letterKeyButtons: [KeyButton] = []
    private var shiftKeyButton: UIButton?
    private var builtKeysSignature: String?
    // Spell-check is MINIMUM by design: it never runs while
    // letters are being typed (that was the keypress lag).
    // It runs only when a word is completed (space /
    // punctuation / return) or Fix all is tapped.
    private var lastSuggestionSignature: String?
    private var suggestionContext: WordContext?
    private var suggestionReplacements: [String?] = [nil, nil, nil]
    private var suggestionBarIsPlaceholder = false
    private var correctCache: [String: Bool] = [:]
    private var guessesCache: [String: [String]] = [:]
    private var checkerAvailableCache: [String: Bool] = [:]
    private static let keyFont = UIFont.systemFont(ofSize: 22)
    private static let secondaryFont = UIFont.systemFont(ofSize: 10)
    private static let specialFont = UIFont.systemFont(ofSize: 17)
    // Slightly taller keys (42 -> 46) with tighter row spacing
    // (10 -> 9): easier to touch, only +16pt total height.
    // 5 rows x 46 + 4 gaps x 9 = 266. Every panel matches this
    // exact height so switching panels never jumps.
    private static let keyRowHeight: CGFloat = 46
    private static let keyRowSpacing: CGFloat = 9
    private static let keysAreaHeight: CGFloat =
        5 * keyRowHeight + 4 * keyRowSpacing

    // MARK: Views
    private let rootStack = UIStackView()
    private let suggestionStack = UIStackView()
    private var suggestionButtons: [UIButton] = []
    private let fixAllButton = UIButton(type: .system)
    private let clipboardButton = UIButton(type: .system)
    private let settingsButton = UIButton(type: .system)
    private let keysStack = UIStackView()
    private let emojiContainer = UIView()
    private var emojiCollection: UICollectionView!
    private let emojiTabStack = UIStackView()
    private var emojiTabButtons: [UIButton] = []
    private var emojiABCButton: UIButton?
    private var emojiDeleteButton: UIButton?
    private var selectedEmojiCategory = 0
    private var selectedEmojiCategoryName: String?
    // Emoji search (Apple-style): search field on top, tapping it
    // shows compact letter keys with a live results strip above.
    private var emojiBottomBar: UIStackView?
    private var emojiSearchField: UIView?
    private var emojiSearchLabel: UILabel?
    private var emojiSearchIcon: UIImageView?
    private var emojiSearchClearButton: UIButton?
    private var emojiSearchCancelButton: UIButton?
    private var emojiSearchKeys: UIStackView?
    private var emojiSearchCaret: UIView?
    private var emojiSearchIconLeading: NSLayoutConstraint?
    private var emojiSearchLabelCentered: NSLayoutConstraint?
    private var emojiSearchKeyRows: [[KeyButton]] = []
    private var emojiSearchShiftKey: KeyButton?
    private var emojiSearchModeKey: KeyButton?
    private var emojiSearchReturnKey: KeyButton?
    private var emojiSearchSpaceKey: KeyButton?
    private var emojiSearchDeleteKey: KeyButton?
    private enum EmojiSearchKeyboardMode { case letters, numbers, symbols }
    private var emojiSearchKeyboardMode: EmojiSearchKeyboardMode = .letters
    private var emojiSearchShift = false
    private var emojiSkinToneStrip: UIStackView?
    private var emojiNoResultsLabel: UILabel?
    private var emojiContainerHeight: NSLayoutConstraint?
    private var emojiCollectionBottomToBar: NSLayoutConstraint?
    private var emojiCollectionBottomToSearchKeys: NSLayoutConstraint?
    private var emojiSearchQuery = ""
    private var emojiSearchTyping = false
    private var filteredEmojis: [String] = []
    private var emojiSearchIndex: [(emoji: String, text: String, words: [String])]?
    private var emojiSearchIndexBuilding = false
    private var emojiSearchActive: Bool {
        emojiSearchTyping || !emojiSearchQuery.isEmpty
    }
    private let panelHeader = UIStackView()
    private let clipboardTabStack = UIStackView()
    private enum ClipboardTab { case all, pinned }
    private var clipboardTab: ClipboardTab = .all
    private let panelScroll = UIScrollView()
    private let panelStack = UIStackView()
    private var panelScrollHeight: NSLayoutConstraint!

    // MARK: Colours (light / dark from settings or system)
    private var isDark: Bool { cachedDark }

    private func refreshCachedSettings() {
        switch Shared.themeValue {
        case "dark": cachedDark = true
        case "light": cachedDark = false
        default: cachedDark = traitCollection.userInterfaceStyle == .dark
        }
        cachedHaptics = Shared.hapticsEnabled
        cachedKeySound = Shared.keySoundEnabled
        cachedAutoCorrect = Shared.autoCorrectEnabled
    }
    private var bgColor: UIColor { isDark ? UIColor(white: 0.11, alpha: 1) : UIColor(red: 0.82, green: 0.83, blue: 0.86, alpha: 1) }
    private var keyColor: UIColor { isDark ? UIColor(white: 0.30, alpha: 1) : .white }
    private var specialKeyColor: UIColor { isDark ? UIColor(white: 0.22, alpha: 1) : .white }
    private var textColor: UIColor { isDark ? .white : .black }
    private var accent: UIColor { .systemBlue }
    // Exact iOS emoji-search palette: the search field is a
    // light-grey pill (not a white bordered key), special
    // search keys are grey, letter keys white, and the
    // selected category sits in a soft grey capsule.
    private var emojiSearchFieldColor: UIColor {
        isDark ? UIColor(white: 1, alpha: 0.16)
               : UIColor(red: 0.90, green: 0.90, blue: 0.92, alpha: 1)
    }
    private var emojiSpecialKeyColor: UIColor {
        isDark ? UIColor(white: 0.22, alpha: 1)
               : UIColor(red: 0.67, green: 0.69, blue: 0.73, alpha: 1)
    }
    private var emojiCategorySelectedColor: UIColor {
        isDark ? UIColor(white: 1, alpha: 0.18)
               : UIColor(white: 0, alpha: 0.10)
    }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        Shared.registerDefaults()
        refreshCachedSettings()
        if !Shared.enabledLanguages.contains(language) { language = .english }
        buildInterface()
        rebuildKeys()
        updateSuggestions()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        language = Shared.selectedLanguage
        if !Shared.enabledLanguages.contains(language) {
            language = .english
            Shared.selectedLanguage = .english
        }
        // Never read the pasteboard here or on a timer: reading
        // UIPasteboard.string outside an explicit user action makes
        // iOS show the "Allow Paste" prompt over and over. The
        // pasteboard is read only when the user opens the clipboard
        // panel (clipboardTapped).
        refreshCachedSettings()
        hapticGenerator.prepare()
        // Rebuilding ~45 keys on every keyboard open is the
        // open-lag; only rebuild when language/theme/panel changed.
        if builtKeysSignature != keysSignature { rebuildKeys() }
        else { updateShiftAppearance() } // shift reset on disappear
        updateSuggestions()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopDeleteTimer()
        // The extension process/VC is reused between appearances, so
        // reset to the letter keys: reopening straight into the
        // clipboard panel would skip clipboardTapped, checkPasteboard
        // would never run, and a fresh copy would not appear. Shift
        // and caps lock likewise must not leak into the next app.
        shift = .off
        lastShiftTap = .distantPast
        if panelScrollHeight != nil { showPanel(.keys) }
    }

    private var lastEmojiWidth: CGFloat = 0

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Emoji cell size depends on width only. Invalidating on
        // every layout pass can retrigger layout endlessly, so
        // only invalidate when the width actually changes.
        let width = emojiCollection?.bounds.width ?? 0
        if width > 0, abs(width - lastEmojiWidth) > 0.5 {
            lastEmojiWidth = width
            emojiCollection?.collectionViewLayout.invalidateLayout()
            // First open: the panel was hidden when built, so
            // the initial scroll offset used a zero/stale width
            // and headers could land cut. Re-scroll once the
            // real width is known.
            if panel == .emoji, !emojiSearchActive {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.panel == .emoji else { return }
                    self.selectEmojiCategory(self.selectedEmojiCategory,
                                             scroll: true)
                }
            }
        }
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        let wasDark = cachedDark
        refreshCachedSettings()
        // rebuildKeys resets suggestion title colours; repaint the
        // bar so the centre correction keeps white-on-blue.
        // Emoji panel/search colours too: a light/dark flip while
        // the panel is open (auto theme at sunset) otherwise
        // leaves the search field and keys in the old theme.
        if cachedDark != wasDark {
            rebuildKeys(); updateSuggestions()
            refreshEmojiPanelColours(); updateEmojiSearchUI()
            // Open panel cards/header were built in the old theme.
            switch panel {
            case .clipboard: buildClipboardPanel(preserveScroll: true)
            case .settings: buildSettingsPanel()
            case .language: buildLanguagePanel()
            default: break
            }
        }
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        // Deliberately NO spell-check here: this fires after
        // every insert/delete, and checking here (even
        // debounced) was the minor keypress lag. Completed-word
        // checks are triggered explicitly by space /
        // punctuation / return / Fix all. A stale correction
        // can never replace the wrong word: suggestionTapped
        // validates the stored context before replacing.
    }

    // MARK: Interface construction

    private func buildInterface() {
        view.backgroundColor = bgColor

        rootStack.axis = .vertical
        rootStack.spacing = 5
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(rootStack)
        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            rootStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),
            rootStack.topAnchor.constraint(equalTo: view.topAnchor, constant: 4),
            rootStack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -4)
        ])

        // Suggestion bar: 3 spelling slots + Fix all + clipboard
        // + gear. Slots are always VISIBLE cards (background +
        // border, blank when no correction), equal width, so
        // the bar layout never jumps while typing.
        suggestionStack.axis = .horizontal
        suggestionStack.spacing = 4
        suggestionStack.distribution = .fill
        suggestionStack.alignment = .fill
        for i in 0..<3 {
            let b = UIButton(type: .system)
            b.tag = i
            b.titleLabel?.font = .systemFont(ofSize: 16)
            b.titleLabel?.lineBreakMode = .byTruncatingTail
            b.titleLabel?.adjustsFontSizeToFitWidth = true
            b.titleLabel?.minimumScaleFactor = 0.7
            b.contentEdgeInsets = UIEdgeInsets(top: 2, left: 4, bottom: 2, right: 4)
            b.backgroundColor = keyColor
            b.layer.cornerRadius = 8
            b.layer.borderWidth = 0.5
            b.layer.borderColor = UIColor.separator.cgColor
            b.layer.masksToBounds = true
            b.setTitleColor(textColor, for: .normal)
            b.setTitleColor(.secondaryLabel, for: .disabled)
            b.setContentHuggingPriority(.defaultLow, for: .horizontal)
            b.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            b.addTarget(self, action: #selector(suggestionTapped(_:)), for: .touchUpInside)
            suggestionButtons.append(b)
            suggestionStack.addArrangedSubview(b)
            if i > 0 {
                b.widthAnchor.constraint(
                    equalTo: suggestionButtons[0].widthAnchor).isActive = true
            }
        }
        fixAllButton.setTitle("Fix all", for: .normal)
        fixAllButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        fixAllButton.titleLabel?.adjustsFontSizeToFitWidth = true
        fixAllButton.titleLabel?.minimumScaleFactor = 0.8
        fixAllButton.setTitleColor(accent, for: .normal)
        fixAllButton.backgroundColor = keyColor
        fixAllButton.layer.cornerRadius = 8
        fixAllButton.layer.borderWidth = 0.5
        fixAllButton.layer.borderColor = UIColor.separator.cgColor
        fixAllButton.layer.masksToBounds = true
        fixAllButton.addTarget(self, action: #selector(fixAllTapped), for: .touchUpInside)
        fixAllButton.widthAnchor.constraint(equalToConstant: 56).isActive = true
        fixAllButton.setContentHuggingPriority(.required, for: .horizontal)
        fixAllButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        suggestionStack.addArrangedSubview(fixAllButton)

        clipboardButton.setImage(UIImage(systemName: "doc.on.clipboard"), for: .normal)
        clipboardButton.tintColor = accent
        clipboardButton.backgroundColor = keyColor
        clipboardButton.layer.cornerRadius = 8
        clipboardButton.layer.borderWidth = 0.5
        clipboardButton.layer.borderColor = UIColor.separator.cgColor
        clipboardButton.layer.masksToBounds = true
        clipboardButton.accessibilityLabel = "Clipboard, last 20 copies"
        clipboardButton.addTarget(self, action: #selector(clipboardTapped), for: .touchUpInside)
        clipboardButton.widthAnchor.constraint(equalToConstant: 36).isActive = true
        clipboardButton.setContentHuggingPriority(.required, for: .horizontal)
        clipboardButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        suggestionStack.addArrangedSubview(clipboardButton)

        settingsButton.setImage(UIImage(systemName: "gearshape"), for: .normal)
        settingsButton.tintColor = accent
        settingsButton.backgroundColor = keyColor
        settingsButton.layer.cornerRadius = 8
        settingsButton.layer.borderWidth = 0.5
        settingsButton.layer.borderColor = UIColor.separator.cgColor
        settingsButton.layer.masksToBounds = true
        settingsButton.accessibilityLabel = "Keyboard settings"
        settingsButton.addTarget(self, action: #selector(settingsTapped), for: .touchUpInside)
        settingsButton.widthAnchor.constraint(equalToConstant: 36).isActive = true
        settingsButton.setContentHuggingPriority(.required, for: .horizontal)
        settingsButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        suggestionStack.addArrangedSubview(settingsButton)
        suggestionStack.heightAnchor.constraint(equalToConstant: 36).isActive = true
        rootStack.addArrangedSubview(suggestionStack)

        keysStack.axis = .vertical
        keysStack.spacing = Self.keyRowSpacing
        rootStack.addArrangedSubview(keysStack)

        // Fixed clean header for clipboard / settings / language.
        // It stays put while the cards below scroll, like the
        // prototype, instead of scrolling away or clipping.
        panelHeader.axis = .horizontal
        panelHeader.alignment = .center
        panelHeader.spacing = 8
        panelHeader.isLayoutMarginsRelativeArrangement = true
        panelHeader.layoutMargins = UIEdgeInsets(top: 2, left: 8, bottom: 2, right: 8)
        panelHeader.isHidden = true
        panelHeader.heightAnchor.constraint(equalToConstant: 44).isActive = true
        rootStack.addArrangedSubview(panelHeader)

        // Clipboard tabs (All copies / Pinned), fixed like the
        // prototype so they never scroll away or clip.
        clipboardTabStack.axis = .horizontal
        clipboardTabStack.spacing = 4
        clipboardTabStack.alignment = .fill
        clipboardTabStack.distribution = .fillEqually
        clipboardTabStack.isLayoutMarginsRelativeArrangement = true
        clipboardTabStack.layoutMargins = UIEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        clipboardTabStack.backgroundColor = keyColor
        clipboardTabStack.layer.cornerRadius = 12
        clipboardTabStack.isHidden = true
        clipboardTabStack.heightAnchor.constraint(equalToConstant: 44).isActive = true
        rootStack.addArrangedSubview(clipboardTabStack)

        panelScroll.isHidden = true
        panelScroll.backgroundColor = .clear
        panelScroll.contentInsetAdjustmentBehavior = .never
        panelScroll.clipsToBounds = true
        panelScroll.showsVerticalScrollIndicator = false
        panelStack.axis = .vertical
        panelStack.spacing = 10
        panelStack.alignment = .fill
        panelStack.distribution = .fill
        panelStack.translatesAutoresizingMaskIntoConstraints = false
        panelScroll.addSubview(panelStack)
        NSLayoutConstraint.activate([
            panelStack.leadingAnchor.constraint(equalTo: panelScroll.leadingAnchor, constant: 4),
            panelStack.trailingAnchor.constraint(equalTo: panelScroll.trailingAnchor, constant: -4),
            panelStack.topAnchor.constraint(equalTo: panelScroll.topAnchor, constant: 6),
            panelStack.bottomAnchor.constraint(equalTo: panelScroll.bottomAnchor, constant: -12),
            panelStack.widthAnchor.constraint(equalTo: panelScroll.widthAnchor, constant: -8)
        ])
        rootStack.addArrangedSubview(panelScroll)
        // Header (44) + spacing (5) + scroll = keys area height.
        panelScrollHeight = panelScroll.heightAnchor.constraint(
            equalToConstant: Self.keysAreaHeight)
        panelScrollHeight.isActive = true

        buildEmojiContainer()
        rootStack.addArrangedSubview(emojiContainer)
        emojiContainerHeight = emojiContainer.heightAnchor.constraint(
            equalToConstant: Self.keysAreaHeight)
        emojiContainerHeight?.isActive = true
        emojiContainer.isHidden = true

        // Character preview popup is always OFF (user request).
    }

    // MARK: Layouts

    private typealias KeyDef = (primary: String, secondary: String?)

    private func letterRows() -> [[KeyDef]] {
        switch language {
        case .english:
            let rows: [[(String, String)]] = [
                // Q row: small symbols shown only on U ,  I "  O .  P ?
                // (long-press inserts them); other keys keep hidden
                // long-press digits with no small label.
                [("q","1"),("w","2"),("e","3"),("r","4"),("t","5"),
                 ("y","6"),("u",","),("i","\""),("o","."),("p","?")],
                Array(zip(Array("asdfghjkl"), Array("!@#$%&*()"))).map { pair in (String(pair.0), String(pair.1)) },
                Array(zip(Array("zxcvbnm"), Array("-_+=:;'"))).map { pair in (String(pair.0), String(pair.1)) }
            ]
            return rows.map { $0.map { (primary: $0.0, secondary: $0.1 as String?) } }
        case .gujarati:
            return [
                ["ક","ખ","ગ","ઘ","ઙ","ચ","છ","જ","ઝ","ઞ"],
                ["ટ","ઠ","ડ","ઢ","ણ","ત","થ","દ","ધ","ન"],
                ["પ","ફ","બ","ભ","મ","ય","ર","લ","વ","શ"]
            ].map { $0.map { (primary: $0, secondary: nil) } }
        case .hindi:
            return [
                ["क","ख","ग","घ","ङ","च","छ","ज","झ","ञ"],
                ["ट","ठ","ड","ढ","ण","त","थ","द","ध","न"],
                ["प","फ","ब","भ","म","य","र","ल","व","श"]
            ].map { $0.map { (primary: $0, secondary: nil) } }
        }
    }

    /// Always-visible number row. Long-press a digit for its symbol
    /// (! @ # ...); no small secondary symbol is shown on the key.
    private func numberRowDefs() -> [KeyDef] {
        Array(zip(Array("1234567890"), Array("!@#$%^&*()")))
            .map { pair in (primary: String(pair.0), secondary: String(pair.1) as String?) }
    }

    private func symbolRows() -> [[String]] {
        // Symbols / vowels only: digits are on the always-visible
        // number row above, so no duplicate digit row here.
        switch language {
        case .english:
            return [
                ["-","/",":",";","(",")","$","&","@","\""],
                [".",",","?","!","'","#","%","*","+","="],
                ["_","\\","|","~","<",">","€","£","¥","•"]
            ]
        case .gujarati:
            return [
                ["અ","આ","ઇ","ઈ","ઉ","ઊ","એ","ઐ","ઓ","ઔ"],
                ["ા","િ","ી","ુ","ૂ","ે","ૈ","ો","ૌ","્"],
                ["ષ","સ","હ","ળ","ં","ઃ","ઁ","ૐ",".","?"]
            ]
        case .hindi:
            return [
                ["अ","आ","इ","ई","उ","ऊ","ए","ऐ","ओ","औ"],
                ["ा","ि","ी","ु","ू","े","ै","ो","ौ","्"],
                ["ष","स","ह","क्ष","त्र","ज्ञ","ं","ः","।","?"]
            ]
        }
    }

    private var keysSignature: String {
        "\(language.rawValue)|\(cachedDark)|\(panel == .symbols)"
    }

    private func rebuildKeys() {
        builtKeysSignature = keysSignature
        lastSuggestionSignature = nil
        letterKeyButtons = []
        shiftKeyButton = nil
        view.backgroundColor = bgColor
        keysStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        // Bar card colours follow the theme; updateSuggestions
        // (called by every rebuild caller) repaints the slots.
        suggestionBarIsPlaceholder = false
        lastSuggestionSignature = nil

        // Always-visible number row, on the main keyboard and
        // above the 123 symbols page.
        keysStack.addArrangedSubview(makeRow(numberRowDefs()))

        if panel == .symbols {
            let rows = symbolRows()
            for row in rows.dropLast() {
                keysStack.addArrangedSubview(makeRow(row.map { (primary: $0, secondary: nil) }))
            }
            // Third row gets a delete key (Apple symbols page has
            // one); without it symbols could not be deleted
            // without going back to ABC first.
            var items: [(UIView, CGFloat)] = (rows.last ?? []).map {
                (makeKey((primary: $0, secondary: nil)) as UIView, 1.0)
            }
            let deleteKey = makeSpecialKey(title: nil, systemImage: "delete.left",
                                           action: #selector(deleteTapped))
            deleteKey.removeTarget(self, action: #selector(deleteTapped),
                                   for: .touchUpInside)
            deleteKey.addTarget(self, action: #selector(deleteTapped),
                                for: .touchDown)
            let hold = UILongPressGestureRecognizer(
                target: self, action: #selector(deleteHeld(_:)))
            hold.minimumPressDuration = 0.4
            deleteKey.addGestureRecognizer(hold)
            items.append((deleteKey, 1.5))
            keysStack.addArrangedSubview(makeWeightedRow(items))
            keysStack.addArrangedSubview(bottomRow(symbolsActive: true))
            return
        }

        let rows = letterRows()
        // Small secondary symbols on the A row and Z row, plus
        // only U , I " O . P ? on the Q row (handled in makeKey).
        // Number row stays clean (no small symbols).
        keysStack.addArrangedSubview(makeRow(rows[0]))
        keysStack.addArrangedSubview(makeRow(rows[1], showSecondary: true))

        // Third row: shift + letters + backspace.
        // Weighted widths (shift/backspace 1.5 units, letters 1 unit):
        // plain .fill let the first flexible key (z) absorb all extra
        // width, which is why z looked 3x wide and x-m were squeezed.
        let shiftKey = makeSpecialKey(
            title: nil,
            systemImage: shift == .caps ? "capslock.fill" : (shift == .on ? "shift.fill" : "shift"),
            action: #selector(shiftTapped))
        shiftKeyButton = shiftKey
        // Shift/delete act on touch-DOWN like Apple; waiting for
        // release felt like keypress delay.
        shiftKey.removeTarget(self, action: #selector(shiftTapped),
                              for: .touchUpInside)
        shiftKey.addTarget(self, action: #selector(shiftTapped),
                           for: .touchDown)
        let deleteKey = makeSpecialKey(title: nil, systemImage: "delete.left",
                                       action: #selector(deleteTapped))
        deleteKey.removeTarget(self, action: #selector(deleteTapped),
                               for: .touchUpInside)
        deleteKey.addTarget(self, action: #selector(deleteTapped),
                            for: .touchDown)
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(deleteHeld(_:)))
        hold.minimumPressDuration = 0.4
        deleteKey.addGestureRecognizer(hold)
        let sideWeight: CGFloat = language == .english ? 1.5 : 1.25
        var items: [(UIView, CGFloat)] = [(shiftKey, sideWeight)]
        items += rows[2].map { (makeKey($0, showSecondary: true) as UIView, 1.0) }
        items.append((deleteKey, sideWeight))
        keysStack.addArrangedSubview(makeWeightedRow(items))

        keysStack.addArrangedSubview(bottomRow(symbolsActive: false))
    }

    private func bottomRow(symbolsActive: Bool) -> UIStackView {
        // Bottom row: 123 / emoji / language (EN/ગુ/हि) / wide blank
        // space / return. No globe (iOS shows its own below).
        // Comma/period are on the symbols page.
        let symbolsKey = makeSpecialKey(title: symbolsActive ? "ABC" : "123", systemImage: nil,
                                        action: #selector(symbolsTapped))
        symbolsKey.titleLabel?.font = .systemFont(ofSize: 17)
        symbolsKey.removeTarget(self, action: #selector(symbolsTapped),
                                for: .touchUpInside)
        symbolsKey.addTarget(self, action: #selector(symbolsTapped),
                             for: .touchDown)
        let emojiKey = makeSpecialKey(title: "😊", systemImage: nil, action: #selector(emojiTapped))
        emojiKey.titleLabel?.font = .systemFont(ofSize: 22)
        let emojiHold = UILongPressGestureRecognizer(target: self, action: #selector(languageHeld(_:)))
        emojiHold.minimumPressDuration = 0.45
        emojiKey.addGestureRecognizer(emojiHold)

        let languageKey = makeSpecialKey(title: language.shortLabel, systemImage: nil,
                                         action: #selector(languageTapped))
        languageKey.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        languageKey.accessibilityLabel = "Keyboard language, tap to change, long press to choose"
        let languageHold = UILongPressGestureRecognizer(target: self, action: #selector(languageHeld(_:)))
        languageHold.minimumPressDuration = 0.45
        languageKey.addGestureRecognizer(languageHold)

        let space = makeSpecialKey(title: nil, systemImage: nil, action: #selector(spaceTapped))
        space.accessibilityLabel = "Space, drag to move cursor"
        // Touch-DOWN like every other key: touch-up space lost
        // rollover races — next letter finger down before the
        // space finger lifted inserted the letter BEFORE the
        // space ("wordnext "). A drag past the cursor
        // threshold removes this space again (spacePanned).
        space.removeTarget(self, action: #selector(spaceTapped),
                           for: .touchUpInside)
        space.addTarget(self, action: #selector(spaceTapped),
                        for: .touchDown)
        let spacePan = UIPanGestureRecognizer(target: self, action: #selector(spacePanned(_:)))
        spacePan.cancelsTouchesInView = true
        space.addGestureRecognizer(spacePan)
        let returnKey = makeSpecialKey(title: nil, systemImage: "arrow.turn.down.left",
                                       action: #selector(returnTapped))
        returnKey.accessibilityLabel = "Return"
        returnKey.removeTarget(self, action: #selector(returnTapped),
                               for: .touchUpInside)
        returnKey.addTarget(self, action: #selector(returnTapped),
                            for: .touchDown)

        return makeWeightedRow([
            (symbolsKey, 1.25), (emojiKey, 1.0), (languageKey, 1.0),
            (space, 4.6), (returnKey, 1.7)
        ])
    }

    /// Horizontal row where each view's width is proportional to its
    /// weight. Every width is constrained relative to the first view,
    /// so Auto Layout has exactly one solution — no key can balloon or
    /// shrink based on its title's intrinsic size.
    private func makeWeightedRow(_ items: [(UIView, CGFloat)]) -> UIStackView {
        let row = KeyRowStackView()
        row.axis = .horizontal
        row.spacing = 5
        row.distribution = .fill
        for (view, _) in items {
            view.setContentHuggingPriority(.defaultLow, for: .horizontal)
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            row.addArrangedSubview(view)
        }
        if let (reference, referenceWeight) = items.first {
            for (view, weight) in items.dropFirst() {
                view.widthAnchor.constraint(
                    equalTo: reference.widthAnchor,
                    multiplier: weight / referenceWeight).isActive = true
            }
        }
        row.heightAnchor.constraint(
            equalToConstant: Self.keyRowHeight).isActive = true
        return row
    }

    private func makeRow(_ defs: [KeyDef], showSecondary: Bool = false) -> UIStackView {
        let keys = defs.map { makeKey($0, showSecondary: showSecondary) }
        var items: [(UIView, CGFloat)] = keys.map { ($0 as UIView, 1.0) }
        if defs.count == 9 {
            // Centre the 9-key row (a-l) like iOS: half-key spacers.
            // The spacers are visual only — a / l touch area extends
            // into them (half a key, ~18pt) so edge taps on a / l
            // are not swallowed by dead space.
            keys.first?.extraHitLeft = 18
            keys.last?.extraHitRight = 18
            items.insert((UIView(), 0.5), at: 0)
            items.append((UIView(), 0.5))
        }
        return makeWeightedRow(items)
    }

    private func makeKey(_ def: KeyDef, showSecondary: Bool = false) -> KeyButton {
        let button = KeyButton(type: .custom)
        button.primary = def.primary
        button.secondary = def.secondary
        // Apple-style labels: lowercase when shift is off,
        // uppercase when shift/caps is on.
        let shown = language == .english
            ? (shift == .off ? def.primary.lowercased() : def.primary.uppercased())
            : def.primary
        button.setTitle(shown, for: .normal)
        button.setTitleColor(textColor, for: .normal)
        button.titleLabel?.font = Self.keyFont
        button.backgroundColor = keyColor
        button.normalBackground = keyColor
        button.highlightedBackground = isDark
            ? UIColor(white: 0.42, alpha: 1)
            : UIColor(red: 0.82, green: 0.83, blue: 0.86, alpha: 1)
        if language == .english, def.primary.count == 1,
           def.primary.first?.isLetter == true {
            letterKeyButtons.append(button)
        }
        button.layer.cornerRadius = 9
        button.layer.shadowColor = UIColor.black.cgColor
        button.layer.shadowOpacity = 0.18
        button.layer.shadowOffset = CGSize(width: 0, height: 1)
        button.layer.shadowRadius = 0
        if let secondary = def.secondary {
            // Long-press inserts the secondary symbol on every row.
            // Small label: A/Z rows, plus U , I " O . P ? on Q row.
            let qRowSymbol = ["u", "i", "o", "p"].contains(def.primary)
            if showSecondary || qRowSymbol {
                let label = UILabel()
                label.text = secondary
                label.font = Self.secondaryFont
                label.textColor = .secondaryLabel
                label.isUserInteractionEnabled = false
                label.translatesAutoresizingMaskIntoConstraints = false
                button.addSubview(label)
                NSLayoutConstraint.activate([
                    label.topAnchor.constraint(equalTo: button.topAnchor, constant: 2),
                    label.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -4)
                ])
            }
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(keyHeld(_:)))
            hold.minimumPressDuration = 0.30
            // Default allowableMovement (10pt) cancelled the
            // long press on edge keys like P when the finger
            // slid slightly, so "?" sometimes never inserted.
            hold.allowableMovement = 30
            hold.cancelsTouchesInView = false
            button.addGestureRecognizer(hold)
        }
        // Insert on touch-DOWN like Apple (shift/delete already
        // did). Touch-up insertion felt heavy and skipped keys:
        // a fast tap that slid off the key edge, or the next
        // finger landing before the previous lifted (rollover,
        // e.g. a then s), never fired touchUpInside.
        button.isMultipleTouchEnabled = true
        button.isExclusiveTouch = false
        button.addTarget(self, action: #selector(keyTapped(_:)), for: .touchDown)
        return button
    }

    private func makeSpecialKey(title: String?, systemImage: String?, action: Selector) -> UIButton {
        let button = KeyButton(type: .custom)
        if let title { button.setTitle(title, for: .normal) }
        if let systemImage {
            button.setImage(UIImage(systemName: systemImage), for: .normal)
            button.tintColor = textColor
        }
        button.setTitleColor(textColor, for: .normal)
        button.titleLabel?.font = Self.specialFont
        button.backgroundColor = specialKeyColor
        button.normalBackground = specialKeyColor
        button.highlightedBackground = isDark
            ? UIColor(white: 0.42, alpha: 1)
            : UIColor(red: 0.82, green: 0.83, blue: 0.86, alpha: 1)
        button.layer.cornerRadius = 9
        button.layer.shadowColor = UIColor.black.cgColor
        button.layer.shadowOpacity = 0.18
        button.layer.shadowOffset = CGSize(width: 0, height: 1)
        button.layer.shadowRadius = 0
        button.addTarget(self, action: action, for: .touchUpInside)
        return button
    }

    // MARK: - Key actions

    private func feedback() {
        if cachedHaptics {
            hapticGenerator.impactOccurred()
            hapticGenerator.prepare()
        }
        if cachedKeySound {
            UIDevice.current.playInputClick()
        }
    }

    /// Shift change without rebuilding every key: retitle the
    /// letter keys and swap the shift icon only.
    private func updateShiftAppearance() {
        // Icon must toggle in every language; only the letter
        // retitling is English-only. (Early return here left the
        // Gujarati/Hindi shift icon stuck after the no-rebuild fix.)
        if language == .english {
            for button in letterKeyButtons {
                button.setTitle(shift == .off
                    ? button.primary.lowercased()
                    : button.primary.uppercased(), for: .normal)
            }
        }
        shiftKeyButton?.setImage(UIImage(systemName:
            shift == .caps ? "capslock.fill"
                : (shift == .on ? "shift.fill" : "shift")), for: .normal)
    }

    @objc private func keyTapped(_ sender: KeyButton) {
        var text = sender.primary
        let resetShift = language == .english && shift == .on
            && text.first?.isLetter == true
        if language == .english, shift != .off {
            text = text.uppercased()
        }
        // Insert first; everything else after, so nothing
        // (rebuild/spell-check/settings) delays the character.
        // Only secondary keys capture the pre-insert context
        // (two cached snapshot reads) for the long-press
        // replace guard in keyHeld.
        editGeneration += 1
        sender.insertGeneration = editGeneration
        sender.insertTime = Date()
        if sender.secondary != nil {
            sender.contextBeforeInsert =
                textDocumentProxy.documentContextBeforeInput
            sender.contextAfterInsert =
                textDocumentProxy.documentContextAfterInput
        }
        sender.insertedOnTouchDown = text
        textDocumentProxy.insertText(text)
        feedback()
        if resetShift { shift = .off; lastShiftTap = .distantPast; updateShiftAppearance() }
        // No spell-check while typing letters/digits. Only a
        // punctuation key completes the word and may check it.
        if Self.completesWord(text) { updateSuggestions() }
        else { clearSuggestionsIfNeeded() }
    }

    /// Punctuation/separators that finish a word. Letters and
    /// digits never trigger a check.
    private static func completesWord(_ text: String) -> Bool {
        guard text.count == 1, let c = text.first else { return false }
        return ".,!?;:\")]}>…।/-".contains(c) // no apostrophe: don't
    }

    @objc private func keyHeld(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began,
              let button = gesture.view as? KeyButton,
              let secondary = button.secondary else { return }
        // The primary already inserted on touch-down; a long
        // press replaces it with the secondary symbol.
        //
        // Do NOT guard on documentContextBeforeInput.hasSuffix
        // alone: that snapshot lags the touch-down insert, so
        // on the first long-press it still showed the text
        // before "p" and the replace was skipped (only "p");
        // the second long-press then replaced its own "p",
        // leaving "p?". Instead validate the pending insert
        // itself: same edit generation (no rollover/delete/
        // cursor move since touch-down), recent, no selection,
        // and the context snapshot is either still the captured
        // base (stale) or base + primary (fresh), with the
        // after-context unchanged (cursor did not move).
        attemptLongPressReplace(button, secondary: secondary,
                                gesture: gesture, retriesLeft: 2)
    }

    private func attemptLongPressReplace(
        _ button: KeyButton, secondary: String,
        gesture: UILongPressGestureRecognizer, retriesLeft: Int) {
        guard let primary = button.insertedOnTouchDown,
              button.insertGeneration == editGeneration,
              let insertTime = button.insertTime,
              Date().timeIntervalSince(insertTime) < 3,
              (textDocumentProxy.selectedText ?? "").isEmpty
        else {
            // Rollover/deleted/cursor moved: inserting the
            // secondary here would leave a stray symbol.
            button.insertedOnTouchDown = nil
            return
        }
        guard contextMatchesPendingInsert(button, primary: primary)
        else {
            // Intermediate snapshot: it caught up part-way
            // (prior fast key reflected, this insert not yet),
            // so neither stale nor fresh matches. The finger
            // is still holding for the symbol — recheck
            // shortly instead of dropping the replace, which
            // looked like the original "only p" bug returning
            // after fast typing. Generation + gesture state
            // are revalidated, so a lift, rollover, or new
            // touch on this key can never trigger it late.
            if retriesLeft > 0 {
                let generation = button.insertGeneration
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.2) { [weak self] in
                    guard let self,
                          gesture.state == .began
                            || gesture.state == .changed,
                          button.insertGeneration == generation
                    else { return }
                    self.attemptLongPressReplace(
                        button, secondary: secondary,
                        gesture: gesture,
                        retriesLeft: retriesLeft - 1)
                }
            } else {
                button.insertedOnTouchDown = nil
            }
            return
        }
        editGeneration += 1
        textDocumentProxy.deleteBackward()
        button.insertedOnTouchDown = nil
        textDocumentProxy.insertText(secondary)
        feedback()
        if Self.completesWord(secondary) { updateSuggestions() }
        else { clearSuggestionsIfNeeded() }
    }

    /// True when the current context snapshot is consistent
    /// with the touch-down insert still being the last edit:
    /// before-context is the captured base (snapshot stale,
    /// insert not reflected yet — the first-long-press case)
    /// or base + primary (snapshot fresh), allowing for the
    /// system truncating long contexts; after-context must be
    /// unchanged, so a cursor move rejects the replace.
    private func contextMatchesPendingInsert(
        _ button: KeyButton, primary: String) -> Bool {
        let base = button.contextBeforeInsert
        let now = textDocumentProxy.documentContextBeforeInput
        let beforeOK: Bool
        switch (base, now) {
        case (nil, nil):
            beforeOK = true
        case let (base?, now?):
            if now == base {
                beforeOK = true // stale snapshot
            } else if now.hasSuffix(primary) {
                // Fresh snapshot. Do NOT require a suffix
                // relationship to base: on a quick repeat
                // long-press the base was captured before the
                // previous replace settled (base "hellop",
                // now "hello?p") and no relationship holds,
                // so the second symbol was dropped. Generation
                // + after-context + selection checks cover
                // cursor moves. A lone primary with a
                // non-empty base is still a cursor move,
                // never truncation that extreme.
                beforeOK = !(now == primary && !base.isEmpty)
            } else {
                // Partial catch-up: rechecked by the caller.
                beforeOK = false
            }
        case (nil, let now?):
            // Base unknown (proxy gave nil at touch-down):
            // empty now is the stale empty field; otherwise
            // accept only a fresh-looking snapshot.
            beforeOK = now.isEmpty || now.hasSuffix(primary)
        case let (base?, nil):
            // Empty base + nil now is a representation flip
            // of the empty field; a non-empty base vanishing
            // means the field changed.
            beforeOK = base.isEmpty
        }
        guard beforeOK else { return false }
        switch (button.contextAfterInsert,
                textDocumentProxy.documentContextAfterInput) {
        case (nil, nil):
            return true
        case let (baseAfter?, nowAfter?):
            // Exact, or truncation of a long after-context.
            // Empty must match exactly: cursor moved back
            // over the inserted char makes nowAfter start
            // with it while baseAfter was empty.
            if baseAfter.isEmpty || nowAfter.isEmpty {
                return baseAfter.isEmpty && nowAfter.isEmpty
            }
            return baseAfter.hasPrefix(nowAfter)
                || nowAfter.hasPrefix(baseAfter)
        default:
            // One side unknown: generation + before-context
            // already validated; do not block the replace.
            return true
        }
    }

    @objc private func shiftTapped() {
        feedback()
        let now = Date()
        // Caps lock only on a double-tap from shift-on. Any two
        // quick taps used to enter caps, so turning shift OFF
        // then quickly back ON (or caps off, then on) wrongly
        // locked caps instead of giving one capital.
        if shift == .on, now.timeIntervalSince(lastShiftTap) < 0.35 {
            shift = .caps
        } else {
            shift = (shift == .off) ? .on : .off
        }
        lastShiftTap = now
        updateShiftAppearance()
    }

    @objc private func deleteTapped() {
        editGeneration += 1
        textDocumentProxy.deleteBackward()
        feedback()
        // Deleting never checks (hold-delete repeats fast);
        // it only clears a now-stale correction, once.
        clearSuggestionsIfNeeded()
    }

    @objc private func deleteHeld(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            stopDeleteTimer()
            deleteTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.editGeneration += 1
                self.textDocumentProxy.deleteBackward()
                self.clearSuggestionsIfNeeded()
            }
        case .ended, .cancelled, .failed:
            stopDeleteTimer()
        default:
            break
        }
    }

    private func stopDeleteTimer() {
        deleteTimer?.invalidate()
        deleteTimer = nil
    }

    @objc private func spacePanned(_ gesture: UIPanGestureRecognizer) {
        // Drag on space bar moves the text cursor, like Apple.
        // Cursor steps start only after a clear drag (24pt).
        // The space itself inserts on touch-down; crossing the
        // threshold removes it again before stepping.
        switch gesture.state {
        case .began:
            spaceDragMoved = false
            spaceCursorConsumed = 0
        case .changed:
            let x = gesture.translation(in: gesture.view).x
            if abs(x) > 24, !spaceDragMoved {
                spaceDragMoved = true
                // It is a cursor drag, not a space tap: undo
                // the touch-down space, unless a rollover
                // letter was typed after it (generation moved),
                // in which case deleting would eat that letter.
                if spaceInsertGeneration == editGeneration {
                    editGeneration += 1
                    textDocumentProxy.deleteBackward()
                    clearSuggestionsIfNeeded()
                }
                spaceInsertGeneration = nil
            }
            guard spaceDragMoved else { return }
            // Steps count only travel BEYOND the 24pt threshold:
            // counting from zero made the cursor jump 3 chars
            // the moment a drag started.
            let effective = x > 24 ? x - 24 : (x < -24 ? x + 24 : 0)
            let steps = Int((effective - spaceCursorConsumed) / 8)
            if steps != 0 {
                editGeneration += 1
                textDocumentProxy.adjustTextPosition(byCharacterOffset: steps)
                spaceCursorConsumed += CGFloat(steps) * 8
                clearSuggestionsIfNeeded()
            }
        case .ended:
            // Space already inserted on touch-down (and removed
            // again if this became a cursor drag): nothing to
            // insert on release, or every tap would double.
            spaceDragMoved = false
            spaceInsertGeneration = nil
        case .cancelled, .failed:
            spaceDragMoved = false
            spaceInsertGeneration = nil
        default:
            break
        }
    }

    @objc private func spaceTapped() {
        editGeneration += 1
        // Auto-correct the current word on space (English / supported checker).
        if cachedAutoCorrect,
           (textDocumentProxy.selectedText ?? "").isEmpty,
           let ctx = currentWordContext(), !ctx.isPrevious,
           let fix = correction(for: ctx.word) {
            replaceWord(ctx, with: fix)
        }
        textDocumentProxy.insertText(" ")
        feedback()
        // Word is complete now: this is the one check.
        updateSuggestions()
        // Record AFTER any auto-correct edit above, so a
        // following cursor drag can undo exactly this space.
        spaceInsertGeneration = editGeneration
    }

    @objc private func returnTapped() {
        editGeneration += 1
        textDocumentProxy.insertText("\n")
        feedback()
        updateSuggestions()
    }

    @objc private func symbolsTapped() {
        feedback()
        panel = (panel == .symbols) ? .keys : .symbols
        showPanel(panel)
        rebuildKeys()
        updateSuggestions() // repaint bar colours reset by rebuild
    }

    // MARK: Language switching

    @objc private func languageTapped() {
        feedback()
        let enabled = Shared.enabledLanguages
        guard enabled.count > 1,
              let idx = enabled.firstIndex(of: language) else { return }
        setLanguage(enabled[(idx + 1) % enabled.count])
    }

    @objc private func languageHeld(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        feedback()
        panel = .language
        buildLanguagePanel()
        showPanel(.language, animated: true)
    }

    private func setLanguage(_ newLanguage: KeyboardLanguage) {
        language = newLanguage
        Shared.selectedLanguage = newLanguage
        shift = .off
        panel = .keys
        showPanel(.keys)
        rebuildKeys()
        updateSuggestions()
    }

    private func buildLanguagePanel() {
        clearPanel()
        setPanelHeader(title: "Language", trailingText: nil)
        for lang in Shared.enabledLanguages {
            let selected = (lang == language)
            let card = makePanelCard()
            let row = UIStackView()
            row.axis = .horizontal
            row.alignment = .center
            row.spacing = 8
            row.isLayoutMarginsRelativeArrangement = true
            row.layoutMargins = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
            row.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(row)
            NSLayoutConstraint.activate([
                row.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                row.trailingAnchor.constraint(equalTo: card.trailingAnchor),
                row.topAnchor.constraint(equalTo: card.topAnchor),
                row.bottomAnchor.constraint(equalTo: card.bottomAnchor)
            ])
            let name = UILabel()
            name.text = lang.displayName
            name.font = .systemFont(ofSize: 16, weight: selected ? .semibold : .regular)
            name.textColor = textColor
            row.addArrangedSubview(name)
            let check = UILabel()
            check.text = selected ? "✓" : ""
            check.font = .systemFont(ofSize: 17, weight: .bold)
            check.textColor = accent
            check.textAlignment = .right
            check.widthAnchor.constraint(equalToConstant: 28).isActive = true
            row.addArrangedSubview(check)
            card.heightAnchor.constraint(greaterThanOrEqualToConstant: 52).isActive = true
            let tap = UIButton(type: .system)
            tap.backgroundColor = .clear
            tap.accessibilityLabel = lang.displayName
            tap.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(tap)
            NSLayoutConstraint.activate([
                tap.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                tap.trailingAnchor.constraint(equalTo: card.trailingAnchor),
                tap.topAnchor.constraint(equalTo: card.topAnchor),
                tap.bottomAnchor.constraint(equalTo: card.bottomAnchor)
            ])
            tap.addAction(UIAction { [weak self] _ in
                self?.feedback()
                self?.setLanguage(lang)
            }, for: .touchUpInside)
            panelStack.addArrangedSubview(card)
        }
        addPanelTitle("Tap EN / ગુ / हि on the keyboard to switch quickly.")
    }

    // MARK: - Panels (emoji / clipboard / language)

    /// Light panel entrance: iOS sheet curve
    /// cubic-bezier(.32,.72,0,1), 350ms, slide-up + fade.
    /// Layer animations only (model alpha/transform stay normal),
    /// so a tap during the slide still works and nothing can be
    /// left invisible if the panel changes mid-animation.
    /// Reduce Motion skips it entirely.
    private func animatePanelEntrance(
        _ views: [UIView], blockInteraction: Bool = true,
        blockDuration: Double = 0.35) {
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        // No tap-blocking: disabling interaction during the
        // slide risked leaving a panel/keys unresponsive if
        // panels switched mid-animation. Layer animation only;
        // taps work immediately at the final position.
        for view in views where !view.isHidden {
            let move = CABasicAnimation(
                keyPath: "transform.translation.y")
            move.fromValue = 18
            move.toValue = 0
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            let group = CAAnimationGroup()
            group.animations = [move, fade]
            group.duration = 0.35
            group.timingFunction = CAMediaTimingFunction(
                controlPoints: 0.32, 0.72, 0, 1)
            view.layer.add(group, forKey: "panelEntrance")
        }
    }

    /// Clipboard/settings/language cards: BlurFade-style
    /// opacity + rise, ease-out cubic-bezier(.22,1,.36,1).
    /// No blur filter (scroll-lag risk); stagger is capped so
    /// a full 20-card clipboard never queues a long cascade.
    private func animatePanelCards() {
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        let now = CACurrentMediaTime()
        for (index, card) in panelStack.arrangedSubviews.enumerated() {
            let move = CABasicAnimation(
                keyPath: "transform.translation.y")
            move.fromValue = 8
            move.toValue = 0
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            let group = CAAnimationGroup()
            group.animations = [move, fade]
            group.duration = 0.35
            group.beginTime = now + min(Double(index), 4) * 0.025
            group.fillMode = .backwards
            group.timingFunction = CAMediaTimingFunction(
                controlPoints: 0.22, 1, 0.36, 1)
            card.layer.add(group, forKey: "panelCardFade")
        }
    }

    private func showPanel(_ newPanel: Panel, animated: Bool = false) {
        if newPanel != .emoji, emojiSearchActive {
            resetEmojiSearch(reload: false)
        }
        panel = newPanel
        let showKeys = (newPanel == .keys || newPanel == .symbols)
        keysStack.isHidden = !showKeys
        emojiContainer.isHidden = (newPanel != .emoji)
        panelScroll.isHidden = showKeys || newPanel == .emoji
        let hasHeader = (newPanel == .clipboard || newPanel == .settings || newPanel == .language)
        panelHeader.isHidden = !hasHeader
        clipboardTabStack.isHidden = (newPanel != .clipboard)
        // Scroll fills keys area minus header/tabs + spacing,
        // so total height matches the keys exactly (no jump).
        panelScrollHeight.constant = newPanel == .clipboard
            ? Self.keysAreaHeight - 98
            : (hasHeader ? Self.keysAreaHeight - 49 : Self.keysAreaHeight)
        view.backgroundColor = bgColor
        emojiContainer.backgroundColor = bgColor
        emojiCollection?.backgroundColor = bgColor
        clipboardTabStack.backgroundColor = keyColor
        // Only explicit panel taps animate. Appear, theme flips,
        // language switches and the 123 page pass animated:false
        // so typing/opening never waits on or replays motion.
        if animated {
            switch newPanel {
            case .emoji:
                animatePanelEntrance([emojiContainer])
            case .clipboard:
                animatePanelEntrance(
                    [panelHeader, clipboardTabStack, panelScroll],
                    blockDuration: 0.45)
                animatePanelCards()
            case .settings, .language:
                animatePanelEntrance(
                    [panelHeader, panelScroll], blockDuration: 0.45)
                animatePanelCards()
            case .keys:
                animatePanelEntrance(
                    [keysStack], blockInteraction: false)
            case .symbols:
                break
            }
        }
    }

    /// Return from a panel to the letter keys. If the 123 symbols
    /// page was built before the panel opened, keysStack still
    /// shows symbol rows while panel says .keys, so ABC looked
    /// dead for one tap. Rebuild only when the signature differs.
    private func returnToKeys(animated: Bool = true) {
        showPanel(.keys, animated: animated)
        if builtKeysSignature != keysSignature {
            rebuildKeys()
            updateSuggestions()
        }
        updateShiftAppearance()
    }

    private func clearPanel() {
        panelStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        panelScroll.setContentOffset(.zero, animated: false)
    }

    /// Fixed header: title left, optional count, ABC back button right.
    private func setPanelHeader(title: String, trailingText: String?) {
        panelHeader.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let label = UILabel()
        label.text = title
        label.font = .systemFont(ofSize: 17, weight: .semibold)
        label.textColor = textColor
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        panelHeader.addArrangedSubview(label)
        if let trailingText {
            let count = UILabel()
            count.text = trailingText
            count.font = .systemFont(ofSize: 13, weight: .semibold)
            count.textColor = .secondaryLabel
            count.setContentHuggingPriority(.required, for: .horizontal)
            panelHeader.addArrangedSubview(count)
        }
        let abc = UIButton(type: .system)
        abc.setTitle("ABC", for: .normal)
        abc.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        abc.setTitleColor(textColor, for: .normal)
        abc.backgroundColor = keyColor
        abc.layer.cornerRadius = 10
        abc.layer.borderWidth = 0.5
        abc.layer.borderColor = UIColor.separator.cgColor
        abc.accessibilityLabel = "Back to keyboard"
        abc.widthAnchor.constraint(equalToConstant: 56).isActive = true
        abc.heightAnchor.constraint(equalToConstant: 36).isActive = true
        abc.setContentHuggingPriority(.required, for: .horizontal)
        abc.addAction(UIAction { [weak self] _ in
            self?.feedback()
            self?.returnToKeys()
        }, for: .touchUpInside)
        panelHeader.addArrangedSubview(abc)
    }

    /// Clean white rounded card used by clipboard/settings/language.
    private func makePanelCard() -> UIView {
        let card = UIView()
        card.backgroundColor = keyColor
        card.layer.cornerRadius = 12
        // Border, not shadow: shadow rendering on every card
        // is a scroll-lag source in clipboard/settings panels.
        card.layer.borderWidth = 0.5
        card.layer.borderColor = UIColor.separator.cgColor
        card.setContentCompressionResistancePriority(.required, for: .vertical)
        return card
    }

    /// Icon-only round action button (copy / pin / delete):
    /// SF Symbol only, never a text label.
    private func makePanelIconButton(systemName: String, tint: UIColor,
                                     label: String) -> UIButton {
        let b = UIButton(type: .system)
        b.setTitle(nil, for: .normal)
        let config = UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        b.setImage(UIImage(systemName: systemName, withConfiguration: config),
                   for: .normal)
        b.tintColor = tint
        b.backgroundColor = bgColor
        b.layer.cornerRadius = 20
        b.accessibilityLabel = label
        b.widthAnchor.constraint(equalToConstant: 40).isActive = true
        b.heightAnchor.constraint(equalToConstant: 40).isActive = true
        b.setContentHuggingPriority(.required, for: .horizontal)
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
        return b
    }

    private func addPanelTitle(_ text: String) {
        let label = UILabel()
        label.text = text
        label.font = .systemFont(ofSize: 13)
        label.textColor = .secondaryLabel
        label.numberOfLines = 0
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        label.setContentHuggingPriority(.required, for: .vertical)
        panelStack.addArrangedSubview(label)
    }

    private func panelButton(title: String) -> UIButton {
        let b = UIButton(type: .system)
        b.setTitle(title, for: .normal)
        b.setTitleColor(textColor, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 16)
        b.contentHorizontalAlignment = .left
        b.contentEdgeInsets = UIEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        b.titleLabel?.lineBreakMode = .byTruncatingTail
        b.setContentCompressionResistancePriority(.required, for: .vertical)
        b.backgroundColor = keyColor
        b.layer.cornerRadius = 12
        b.layer.borderWidth = 0.5
        b.layer.borderColor = UIColor.separator.cgColor
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 52).isActive = true
        return b
    }

    @objc private func emojiTapped() {
        feedback()
        if panel == .emoji {
            returnToKeys(); return
        }
        showPanel(.emoji, animated: true)
        buildEmojiPanel()
    }

    // MARK: Apple-style emoji panel
    //
    // Full Unicode emoji set in Apple categories, 8-column scrolling
    // grid with section headers, category tab bar at the bottom with
    // ABC (back to letters) and backspace — like the iOS emoji
    // keyboard. The old panel had only ~66 emojis in stretched rows.

    private struct EmojiCategory {
        let name: String
        let icon: String
        let emojis: [String]
    }

    private var cachedEmojiCategories: [EmojiCategory]?
    private var emojiCategories: [EmojiCategory] {
        // Cached: this was a computed property rebuilding the
        // category array and reading recents from defaults for
        // EVERY cell/header/count query while scrolling.
        // Refreshed on panel open (buildEmojiPanel), so counts
        // stay stable while the panel is open.
        if let cachedEmojiCategories { return cachedEmojiCategories }
        // No empty Frequently Used section: its header stacked
        // directly on the Smileys header looked like broken,
        // overlapping UI. It appears once recents exist.
        let recents = recentEmojis()
        var categories: [EmojiCategory] = []
        if !recents.isEmpty {
            categories.append(EmojiCategory(name: "Frequently Used",
                                            icon: "🕘", emojis: recents))
        }
        categories += EmojiData.categories.map { category in
            // Source lists contain duplicates (Symbols/Food);
            // showing the same emoji twice looks broken.
            var seen = Set<String>()
            let unique = category.emojis.filter { seen.insert($0).inserted }
            return EmojiCategory(name: category.name, icon: category.icon,
                                 emojis: unique)
        }
        cachedEmojiCategories = categories
        return categories
    }

    private func buildEmojiContainer() {
        emojiContainer.backgroundColor = bgColor
        emojiContainer.clipsToBounds = true

        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .vertical
        layout.minimumInteritemSpacing = 2
        layout.minimumLineSpacing = 2
        layout.sectionInset = UIEdgeInsets(top: 4, left: 8, bottom: 10, right: 8)
        layout.headerReferenceSize = CGSize(width: 0, height: 34)
        // Headers are NOT sticky: pinned headers overlapped
        // each other while scrolling (Frequently Used / Smileys
        // colliding, emojis cut under them). Plain opaque
        // headers scroll with their section, never overlap.
        layout.sectionHeadersPinToVisibleBounds = false

        emojiCollection = UICollectionView(frame: .zero, collectionViewLayout: layout)
        emojiCollection.backgroundColor = bgColor
        emojiCollection.contentInset = .zero
        emojiCollection.scrollIndicatorInsets = .zero
        emojiCollection.clipsToBounds = true
        emojiCollection.dataSource = self
        emojiCollection.delegate = self
        emojiCollection.showsVerticalScrollIndicator = false
        emojiCollection.showsHorizontalScrollIndicator = false
        // Long-press a person/hand emoji for skin tones, like iOS.
        let skinTonePress = UILongPressGestureRecognizer(
            target: self, action: #selector(emojiLongPressed(_:)))
        skinTonePress.minimumPressDuration = 0.35
        emojiCollection.addGestureRecognizer(skinTonePress)
        emojiCollection.contentInsetAdjustmentBehavior = .never
        emojiCollection.register(EmojiCell.self, forCellWithReuseIdentifier: "emoji")
        emojiCollection.register(EmojiHeader.self,
                                 forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
                                 withReuseIdentifier: "header")
        emojiCollection.translatesAutoresizingMaskIntoConstraints = false
        emojiContainer.addSubview(emojiCollection)

        // Search row: [magnifier Search emoji  x]  Cancel
        // A custom field (not UITextField): a real text field in a
        // keyboard extension would fight the host app for focus.
        // Tapping it shows our own compact letter keys below.
        let searchRow = UIStackView()
        searchRow.axis = .horizontal
        searchRow.spacing = 10
        searchRow.alignment = .fill
        searchRow.translatesAutoresizingMaskIntoConstraints = false
        emojiContainer.addSubview(searchRow)

        let field = UIView()
        // iOS: light-grey pill, no border, fully rounded ends.
        field.backgroundColor = emojiSearchFieldColor
        field.layer.cornerRadius = 18
        field.layer.masksToBounds = true
        field.accessibilityLabel = "Search Emoji"
        field.isAccessibilityElement = true
        field.accessibilityTraits = .button
        let fieldTap = UITapGestureRecognizer(
            target: self, action: #selector(emojiSearchFieldTapped))
        // Delegate rejects touches on the clear (x) button inside
        // the field, which would otherwise ALSO fire this tap:
        // after Done, x reopened search typing instead of exiting.
        fieldTap.delegate = self
        field.addGestureRecognizer(fieldTap)
        emojiSearchField = field
        searchRow.addArrangedSubview(field)

        let icon = UIImageView(image: UIImage(
            systemName: "magnifyingglass",
            withConfiguration: UIImage.SymbolConfiguration(
                pointSize: 15, weight: .semibold)))
        icon.tintColor = .secondaryLabel
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        field.addSubview(icon)
        emojiSearchIcon = icon

        let searchLabel = UILabel()
        searchLabel.text = "Search Emoji"
        searchLabel.font = .systemFont(ofSize: 17)
        searchLabel.textColor = .secondaryLabel
        // Head truncation: a long query keeps the last typed
        // characters visible, like a real search field.
        searchLabel.lineBreakMode = .byTruncatingHead
        searchLabel.translatesAutoresizingMaskIntoConstraints = false
        field.addSubview(searchLabel)
        emojiSearchLabel = searchLabel
        searchLabel.setContentHuggingPriority(.required, for: .horizontal)
        // Blinking blue caret while typing, like a real iOS
        // search field. Hidden when search is not active.
        let caret = UIView()
        caret.backgroundColor = accent
        caret.layer.cornerRadius = 1
        caret.isHidden = true
        caret.translatesAutoresizingMaskIntoConstraints = false
        field.addSubview(caret)
        emojiSearchCaret = caret

        let clear = UIButton(type: .system)
        clear.setImage(UIImage(
            systemName: "xmark.circle.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 17)),
            for: .normal)
        clear.tintColor = .secondaryLabel
        clear.accessibilityLabel = "Clear search"
        clear.isHidden = true
        clear.addAction(UIAction { [weak self] _ in
            self?.emojiSearchClearTapped()
        }, for: .touchUpInside)
        clear.translatesAutoresizingMaskIntoConstraints = false
        field.addSubview(clear)
        emojiSearchClearButton = clear

        // Empty + inactive: icon + placeholder centred in the
        // pill (iOS search-bar look). Active: both move left
        // and the caret follows the typed text.
        emojiSearchIconLeading = icon.leadingAnchor.constraint(
            equalTo: field.leadingAnchor, constant: 12)
        emojiSearchLabelCentered = searchLabel.centerXAnchor.constraint(
            equalTo: field.centerXAnchor, constant: 11)
        NSLayoutConstraint.activate([
            icon.trailingAnchor.constraint(
                equalTo: searchLabel.leadingAnchor, constant: -6),
            icon.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            searchLabel.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            searchLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: clear.leadingAnchor, constant: -8),
            caret.leadingAnchor.constraint(
                equalTo: searchLabel.trailingAnchor, constant: 2),
            caret.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            caret.widthAnchor.constraint(equalToConstant: 2),
            caret.heightAnchor.constraint(equalToConstant: 22),
            clear.trailingAnchor.constraint(equalTo: field.trailingAnchor, constant: -4),
            clear.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            clear.widthAnchor.constraint(equalToConstant: 28),
            clear.heightAnchor.constraint(equalToConstant: 28)
        ])
        emojiSearchLabelCentered?.isActive = true

        let cancel = UIButton(type: .system)
        cancel.setTitle("Cancel", for: .normal)
        cancel.titleLabel?.font = .systemFont(ofSize: 17)
        cancel.setTitleColor(accent, for: .normal)
        cancel.isHidden = true
        cancel.setContentHuggingPriority(.required, for: .horizontal)
        cancel.setContentCompressionResistancePriority(.required, for: .horizontal)
        cancel.addAction(UIAction { [weak self] _ in
            self?.feedback()
            self?.resetEmojiSearch(reload: true)
        }, for: .touchUpInside)
        emojiSearchCancelButton = cancel
        searchRow.addArrangedSubview(cancel)

        let noResults = UILabel()
        noResults.text = "No emoji found"
        noResults.font = .systemFont(ofSize: 16)
        noResults.textColor = .secondaryLabel
        noResults.textAlignment = .center
        noResults.isHidden = true
        noResults.translatesAutoresizingMaskIntoConstraints = false
        emojiContainer.addSubview(noResults)
        emojiNoResultsLabel = noResults

        // Search keyboard exactly like iOS: QWERTY rows (2nd row
        // inset, shift + delete flanking the 3rd row), then
        // 123 / space / return along the bottom. Keys retitle
        // for the 123 and #+= pages instead of rebuilding.
        let searchKeys = UIStackView()
        searchKeys.axis = .vertical
        searchKeys.spacing = 8
        searchKeys.distribution = .fillEqually
        searchKeys.isHidden = true
        searchKeys.translatesAutoresizingMaskIntoConstraints = false
        emojiContainer.addSubview(searchKeys)
        emojiSearchKeys = searchKeys
        emojiSearchKeyRows = []
        for (rowIndex, rowLetters) in ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
            .enumerated() {
            let row = KeyRowStackView()
            row.hitExpansionY = 4
            row.axis = .horizontal
            row.spacing = 5
            row.alignment = .fill
            if rowIndex == 1 {
                // iOS insets the home row on both sides.
                row.isLayoutMarginsRelativeArrangement = true
                row.layoutMargins = UIEdgeInsets(
                    top: 0, left: 18, bottom: 0, right: 18)
            }
            if rowIndex == 2 {
                let shiftKey = makeEmojiSearchKey(
                    title: nil, systemImage: "shift") { [weak self] in
                    self?.emojiSearchShiftTapped()
                }
                shiftKey.widthAnchor.constraint(
                    equalToConstant: 42).isActive = true
                emojiSearchShiftKey = shiftKey
                row.addArrangedSubview(shiftKey)
            }
            let letters = UIStackView()
            letters.axis = .horizontal
            letters.spacing = 5
            letters.distribution = .fillEqually
            var rowButtons: [KeyButton] = []
            for (colIndex, letter) in rowLetters.enumerated() {
                let key = makeEmojiSearchKey(
                    title: String(letter)) { [weak self] in
                    self?.emojiSearchKeyTapped(row: rowIndex, col: colIndex)
                }
                rowButtons.append(key)
                letters.addArrangedSubview(key)
            }
            emojiSearchKeyRows.append(rowButtons)
            row.addArrangedSubview(letters)
            if rowIndex == 2 {
                let deleteKey = makeEmojiSearchKey(
                    title: nil, systemImage: "delete.left") { [weak self] in
                    self?.emojiSearchDelete()
                }
                deleteKey.widthAnchor.constraint(
                    equalToConstant: 42).isActive = true
                let searchDeleteHold = UILongPressGestureRecognizer(
                    target: self,
                    action: #selector(emojiSearchDeleteHeld(_:)))
                searchDeleteHold.minimumPressDuration = 0.4
                deleteKey.addGestureRecognizer(searchDeleteHold)
                emojiSearchDeleteKey = deleteKey
                row.addArrangedSubview(deleteKey)
            }
            searchKeys.addArrangedSubview(row)
        }
        let searchBottom = KeyRowStackView()
        searchBottom.hitExpansionY = 4
        searchBottom.axis = .horizontal
        searchBottom.spacing = 5
        searchBottom.distribution = .fill
        let modeKey = makeEmojiSearchKey(title: "123") { [weak self] in
            self?.emojiSearchModeTapped()
        }
        modeKey.widthAnchor.constraint(equalToConstant: 64).isActive = true
        emojiSearchModeKey = modeKey
        let spaceKey = makeEmojiSearchKey(title: "space") { [weak self] in
            self?.emojiSearchType(" ")
        }
        emojiSearchSpaceKey = spaceKey
        let returnKey = makeEmojiSearchKey(title: "return") { [weak self] in
            self?.emojiSearchDone()
        }
        returnKey.widthAnchor.constraint(equalToConstant: 92).isActive = true
        emojiSearchReturnKey = returnKey
        searchBottom.addArrangedSubview(modeKey)
        searchBottom.addArrangedSubview(spaceKey)
        searchBottom.addArrangedSubview(returnKey)
        searchKeys.addArrangedSubview(searchBottom)

        // Bottom bar: ABC | category tabs | backspace (Apple layout).
        let bar = UIStackView()
        bar.axis = .horizontal
        bar.spacing = 0
        bar.alignment = .fill
        bar.translatesAutoresizingMaskIntoConstraints = false
        emojiContainer.addSubview(bar)
        emojiBottomBar = bar

        let abc = UIButton(type: .system)
        abc.setTitle("ABC", for: .normal)
        abc.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
        abc.setTitleColor(textColor, for: .normal)
        abc.accessibilityLabel = "Back to letters"
        abc.addAction(UIAction { [weak self] _ in
            self?.feedback()
            self?.returnToKeys()
        }, for: .touchUpInside)
        abc.widthAnchor.constraint(equalToConstant: 46).isActive = true
        emojiABCButton = abc
        bar.addArrangedSubview(abc)

        let tabScroll = UIScrollView()
        tabScroll.showsHorizontalScrollIndicator = false
        emojiTabStack.axis = .horizontal
        emojiTabStack.spacing = 1
        emojiTabStack.alignment = .center
        emojiTabStack.translatesAutoresizingMaskIntoConstraints = false
        tabScroll.addSubview(emojiTabStack)
        NSLayoutConstraint.activate([
            emojiTabStack.leadingAnchor.constraint(equalTo: tabScroll.leadingAnchor),
            emojiTabStack.trailingAnchor.constraint(equalTo: tabScroll.trailingAnchor),
            emojiTabStack.topAnchor.constraint(equalTo: tabScroll.topAnchor),
            emojiTabStack.bottomAnchor.constraint(equalTo: tabScroll.bottomAnchor),
            emojiTabStack.heightAnchor.constraint(equalTo: tabScroll.heightAnchor)
        ])
        bar.addArrangedSubview(tabScroll)

        let delete = UIButton(type: .system)
        delete.setImage(UIImage(
            systemName: "delete.left",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 20)),
            for: .normal)
        delete.tintColor = textColor
        delete.accessibilityLabel = "Delete"
        delete.addTarget(self, action: #selector(deleteTapped), for: .touchDown)
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(deleteHeld(_:)))
        hold.minimumPressDuration = 0.4
        delete.addGestureRecognizer(hold)
        delete.widthAnchor.constraint(equalToConstant: 46).isActive = true
        emojiDeleteButton = delete
        bar.addArrangedSubview(delete)

        // Skin-tone picker: floating pill of variants shown on
        // long-press, like the iOS popover. Hidden by default.
        let skinStrip = UIStackView()
        skinStrip.axis = .horizontal
        skinStrip.spacing = 2
        skinStrip.alignment = .center
        skinStrip.isLayoutMarginsRelativeArrangement = true
        skinStrip.layoutMargins = UIEdgeInsets(
            top: 4, left: 8, bottom: 4, right: 8)
        skinStrip.backgroundColor = keyColor
        skinStrip.layer.cornerRadius = 16
        skinStrip.layer.borderWidth = 0.5
        skinStrip.layer.borderColor = UIColor.separator.cgColor
        skinStrip.layer.shadowColor = UIColor.black.cgColor
        skinStrip.layer.shadowOpacity = 0.18
        skinStrip.layer.shadowOffset = CGSize(width: 0, height: 2)
        skinStrip.layer.shadowRadius = 6
        skinStrip.isHidden = true
        skinStrip.translatesAutoresizingMaskIntoConstraints = false
        emojiContainer.addSubview(skinStrip)
        emojiSkinToneStrip = skinStrip

        // Search row on top, grid below it, bottom bar last.
        // While typing a search, the letter keys replace the
        // bottom bar and the grid shrinks to a results strip;
        // the suggestion bar hides and the panel grows by the
        // same 41pt so total keyboard height never jumps.
        emojiCollectionBottomToBar = emojiCollection.bottomAnchor
            .constraint(equalTo: bar.topAnchor)
        emojiCollectionBottomToSearchKeys = emojiCollection.bottomAnchor
            .constraint(equalTo: searchKeys.topAnchor, constant: -2)
        NSLayoutConstraint.activate([
            searchRow.leadingAnchor.constraint(
                equalTo: emojiContainer.leadingAnchor, constant: 12),
            searchRow.trailingAnchor.constraint(
                equalTo: emojiContainer.trailingAnchor, constant: -12),
            searchRow.topAnchor.constraint(
                equalTo: emojiContainer.topAnchor, constant: 8),
            searchRow.heightAnchor.constraint(equalToConstant: 36),
            emojiCollection.leadingAnchor.constraint(equalTo: emojiContainer.leadingAnchor),
            emojiCollection.trailingAnchor.constraint(equalTo: emojiContainer.trailingAnchor),
            emojiCollection.topAnchor.constraint(
                equalTo: searchRow.bottomAnchor, constant: 2),
            bar.leadingAnchor.constraint(equalTo: emojiContainer.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: emojiContainer.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: emojiContainer.bottomAnchor),
            bar.heightAnchor.constraint(equalToConstant: 44),
            searchKeys.leadingAnchor.constraint(
                equalTo: emojiContainer.leadingAnchor, constant: 3),
            searchKeys.trailingAnchor.constraint(
                equalTo: emojiContainer.trailingAnchor, constant: -3),
            searchKeys.bottomAnchor.constraint(
                equalTo: emojiContainer.bottomAnchor, constant: -5),
            searchKeys.heightAnchor.constraint(equalToConstant: 188),
            skinStrip.centerXAnchor.constraint(
                equalTo: emojiContainer.centerXAnchor),
            skinStrip.centerYAnchor.constraint(
                equalTo: emojiCollection.centerYAnchor),
            noResults.centerXAnchor.constraint(
                equalTo: emojiCollection.centerXAnchor),
            noResults.centerYAnchor.constraint(
                equalTo: emojiCollection.centerYAnchor)
        ])
        emojiCollectionBottomToBar?.isActive = true
    }

    /// Search field/keys and bottom bar are built once; refresh
    /// theme colours on panel open and on a light/dark flip so
    /// neither leaves stale colours. Does not touch search
    /// state, so it is safe mid-search.
    private func refreshEmojiPanelColours() {
        emojiSearchField?.backgroundColor = emojiSearchFieldColor
        emojiSkinToneStrip?.backgroundColor = keyColor
        refreshEmojiSearchKeys()
        emojiABCButton?.setTitleColor(textColor, for: .normal)
        emojiDeleteButton?.tintColor = textColor
        refreshEmojiTabAppearance()
        emojiContainer.backgroundColor = bgColor
        emojiCollection?.backgroundColor = bgColor
        // Existing section headers carry the old theme's
        // colours until reused; reload repaints them.
        emojiCollection?.reloadData()
    }

    /// iOS category bar: grey outline icons, selected one
    /// black/white inside a soft grey capsule.
    private func refreshEmojiTabAppearance() {
        for (i, b) in emojiTabButtons.enumerated() {
            let selected = i == selectedEmojiCategory && !emojiSearchActive
            b.backgroundColor = selected ? emojiCategorySelectedColor : .clear
            b.tintColor = selected ? textColor : .secondaryLabel
        }
    }

    /// SF Symbol for each category, like the iOS bar (clock,
    /// smiley, paw, food, sport, car, bulb, heart, flag).
    private func emojiCategorySymbol(_ name: String) -> String {
        switch name {
        case "Frequently Used": return "clock"
        case "Smileys & People": return "face.smiling"
        case "Animals & Nature": return "pawprint"
        case "Food & Drink": return "fork.knife"
        case "Activity": return "soccerball"
        case "Travel & Places": return "car"
        case "Objects": return "lightbulb"
        case "Symbols": return "heart"
        case "Flags": return "flag"
        default: return "face.smiling"
        }
    }

    private func buildEmojiPanel() {
        resetEmojiSearch(reload: false)
        cachedEmojiCategories = nil
        refreshEmojiPanelColours()
        // Rebuild category tabs (recents count can change selection).
        emojiTabStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        emojiTabButtons = []
        for (index, category) in emojiCategories.enumerated() {
            let b = UIButton(type: .system)
            // Grey outline category icons like iOS, not colour
            // emojis. Fall back to the emoji if a symbol name is
            // unavailable on this iOS version.
            let symbol = UIImage(
                systemName: emojiCategorySymbol(category.name),
                withConfiguration: UIImage.SymbolConfiguration(
                    pointSize: 17, weight: .regular))
            if let symbol {
                b.setImage(symbol, for: .normal)
            } else {
                b.setTitle(category.icon, for: .normal)
                b.titleLabel?.font = .systemFont(ofSize: 18)
            }
            b.accessibilityLabel = category.name
            b.tintColor = .secondaryLabel
            b.tag = index
            b.layer.cornerRadius = 16
            b.widthAnchor.constraint(equalToConstant: 32).isActive = true
            b.heightAnchor.constraint(equalToConstant: 32).isActive = true
            b.addAction(UIAction { [weak self] _ in
                self?.selectEmojiCategory(index, scroll: true)
            }, for: .touchUpInside)
            emojiTabStack.addArrangedSubview(b)
            emojiTabButtons.append(b)
        }
        // Restore by NAME: inserting Frequently Used shifts every
        // index by one, so a saved index reopened the wrong
        // category after recents first appeared.
        if let name = selectedEmojiCategoryName,
           let idx = emojiCategories.firstIndex(where: { $0.name == name }) {
            selectedEmojiCategory = idx
        }
        selectedEmojiCategory = min(max(0, selectedEmojiCategory),
                                    max(0, emojiCategories.count - 1))
        if emojiCategories.indices.contains(selectedEmojiCategory) {
            selectedEmojiCategoryName =
                emojiCategories[selectedEmojiCategory].name
        }
        emojiCollection.reloadData()
        emojiContainer.layoutIfNeeded()
        selectEmojiCategory(selectedEmojiCategory, scroll: true)
        // Layout may settle a runloop later (panel was hidden);
        // re-scroll then so the header is never cut.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.panel == .emoji else { return }
            self.selectEmojiCategory(self.selectedEmojiCategory, scroll: true)
        }
    }

    private func selectEmojiCategory(_ index: Int, scroll: Bool) {
        if emojiSearchActive { return }
        guard emojiCategories.indices.contains(index) else { return }
        selectedEmojiCategory = index
        selectedEmojiCategoryName = emojiCategories[index].name
        refreshEmojiTabAppearance()
        guard scroll, index < emojiCategories.count,
              !emojiCategories[index].emojis.isEmpty else { return }
        emojiCollection.layoutIfNeeded()
        // Scroll exactly to the section header's top so the full
        // 34pt header is visible (no partial/blurred title).
        if let attrs = emojiCollection.layoutAttributesForSupplementaryElement(
            ofKind: UICollectionView.elementKindSectionHeader,
            at: IndexPath(item: 0, section: index)) {
            let maxY = max(0, emojiCollection.contentSize.height
                           - emojiCollection.bounds.height)
            let y = min(max(0, attrs.frame.minY), maxY)
            emojiCollection.setContentOffset(CGPoint(x: 0, y: y), animated: false)
        } else {
            emojiCollection.scrollToItem(
                at: IndexPath(item: 0, section: index),
                at: .top, animated: false)
        }
    }

    // MARK: Emoji collection

    func numberOfSections(in collectionView: UICollectionView) -> Int {
        emojiSearchActive ? 1 : emojiCategories.count
    }

    func collectionView(_ collectionView: UICollectionView,
                        numberOfItemsInSection section: Int) -> Int {
        if emojiSearchActive { return filteredEmojis.count }
        // Guard like every other emoji access: a stale section
        // after a search-state flip must return 0, not crash.
        guard emojiCategories.indices.contains(section) else { return 0 }
        return emojiCategories[section].emojis.count
    }

    func collectionView(_ collectionView: UICollectionView,
                        cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: "emoji", for: indexPath) as! EmojiCell
        if emojiSearchActive {
            cell.label.text = filteredEmojis.indices.contains(indexPath.item)
                ? filteredEmojis[indexPath.item] : nil
        } else if emojiCategories.indices.contains(indexPath.section),
                  emojiCategories[indexPath.section].emojis
                    .indices.contains(indexPath.item) {
            cell.label.text =
                emojiCategories[indexPath.section].emojis[indexPath.item]
        } else {
            cell.label.text = nil
        }
        return cell
    }

    func collectionView(_ collectionView: UICollectionView,
                        viewForSupplementaryElementOfKind kind: String,
                        at indexPath: IndexPath) -> UICollectionReusableView {
        let header = collectionView.dequeueReusableSupplementaryView(
            ofKind: kind, withReuseIdentifier: "header",
            for: indexPath) as! EmojiHeader
        header.label.text = emojiSearchActive
            ? "" : (emojiCategories.indices.contains(indexPath.section)
                    ? emojiCategories[indexPath.section].name : "")
        header.label.textColor = isDark ? .lightGray : .darkGray
        header.backgroundColor = bgColor
        header.contentView.backgroundColor = bgColor
        return header
    }

    func collectionView(_ collectionView: UICollectionView,
                        layout collectionViewLayout: UICollectionViewLayout,
                        referenceSizeForHeaderInSection section: Int) -> CGSize {
        // No header over search results.
        emojiSearchActive ? .zero
            : CGSize(width: collectionView.bounds.width, height: 34)
    }

    func collectionView(_ collectionView: UICollectionView,
                        layout collectionViewLayout: UICollectionViewLayout,
                        sizeForItemAt indexPath: IndexPath) -> CGSize {
        if emojiSearchTyping {
            // One horizontal results strip above the search
            // keyboard, like iOS.
            return CGSize(width: 48, height: 50)
        }
        // 7 columns (was 8) with a bigger glyph, per user ask
        // for a little bit bigger emojis.
        let available = collectionView.bounds.width - 16 - 6 * 2
        let side = max(40, floor(available / 7))
        return CGSize(width: side, height: 50)
    }

    func collectionView(_ collectionView: UICollectionView,
                        didSelectItemAt indexPath: IndexPath) {
        let emoji: String
        if emojiSearchActive {
            guard filteredEmojis.indices.contains(indexPath.item) else { return }
            emoji = filteredEmojis[indexPath.item]
        } else {
            guard emojiCategories.indices.contains(indexPath.section),
                  emojiCategories[indexPath.section].emojis
                    .indices.contains(indexPath.item) else { return }
            emoji = emojiCategories[indexPath.section].emojis[indexPath.item]
        }
        emojiSkinToneStrip?.isHidden = true
        editGeneration += 1
        textDocumentProxy.insertText(emoji)
        feedback()
        rememberEmoji(emoji)
        clearSuggestionsIfNeeded()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        emojiSkinToneStrip?.isHidden = true
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === emojiCollection, panel == .emoji,
              !emojiSearchActive,
              let visible = emojiCollection.indexPathsForVisibleItems.min()
        else { return }
        if visible.section != selectedEmojiCategory {
            selectedEmojiCategory = visible.section
            if emojiCategories.indices.contains(visible.section) {
                selectedEmojiCategoryName =
                    emojiCategories[visible.section].name
            }
            refreshEmojiTabAppearance()
        }
    }


    // MARK: Emoji search
    //
    // Names come from Unicode itself: applyingTransform
    // (.toUnicodeName) turns a scalar into \\N{GRINNING FACE}.
    // The index is built once, lazily, on a background queue so
    // the first tap never hitches, then cached for the session.
    // A small synonym table covers words people actually type
    // (happy, love, laugh...) that are not in Unicode names.

    private func makeEmojiSearchKey(
        title: String?, systemImage: String? = nil,
        action: @escaping () -> Void) -> KeyButton {
        let b = KeyButton(type: .system)
        b.setTitle(title, for: .normal)
        if let systemImage {
            b.setImage(UIImage(systemName: systemImage), for: .normal)
        }
        b.titleLabel?.font = .systemFont(ofSize: 22)
        b.setTitleColor(textColor, for: .normal)
        b.tintColor = textColor
        b.normalBackground = keyColor
        b.highlightedBackground = emojiSpecialKeyColor
        b.backgroundColor = keyColor
        // iOS key look: 8.5pt corners, soft bottom shadow,
        // no border.
        b.layer.cornerRadius = 8.5
        b.layer.shadowColor = UIColor.black.cgColor
        b.layer.shadowOpacity = 0.22
        b.layer.shadowOffset = CGSize(width: 0, height: 1)
        b.layer.shadowRadius = 0.5
        // Touch-down like Apple search keys; release-only felt laggy.
        b.addAction(UIAction { [weak self] _ in
            self?.feedback()
            action()
        }, for: .touchDown)
        return b
    }

    /// Rows for each search-keyboard page. Counts match the
    /// built buttons (10 / 9 / 7); the symbols page hides the
    /// extra home-row keys like iOS does.
    private func emojiSearchRowText(_ row: Int) -> [String] {
        switch emojiSearchKeyboardMode {
        case .letters:
            let rows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
            return rows[row].map { emojiSearchShift
                ? String($0).uppercased() : String($0) }
        case .numbers:
            return [["1","2","3","4","5","6","7","8","9","0"],
                    ["-","/",":",";","(",")","$","&","@"],
                    ["",".",",","?","!","'",""]][row]
        case .symbols:
            return [["[","]","{","}","#","%","^","*","+","="],
                    ["_","\\","|","~","<",">","€","£","¥"],
                    ["",".",",","?","!","'",""]][row]
        }
    }

    /// Retitle + recolour the search keyboard for its page,
    /// shift state and theme. Letter keys white, special keys
    /// (shift/delete/123/return) grey, space white — iOS.
    private func refreshEmojiSearchKeys() {
        for (row, buttons) in emojiSearchKeyRows.enumerated() {
            let texts = emojiSearchRowText(row)
            for (col, b) in buttons.enumerated() {
                if col < texts.count {
                    b.isHidden = false
                    // Blank padding keys centre the symbols row;
                    // keep their width, show nothing.
                    b.alpha = texts[col].isEmpty ? 0 : 1
                    b.isEnabled = !texts[col].isEmpty
                    b.setTitle(texts[col], for: .normal)
                    b.titleLabel?.font = .systemFont(
                        ofSize: emojiSearchKeyboardMode == .letters ? 22 : 20)
                } else {
                    b.isHidden = true
                }
                b.normalBackground = keyColor
                b.highlightedBackground = emojiSpecialKeyColor
                b.backgroundColor = keyColor
                b.setTitleColor(textColor, for: .normal)
                b.tintColor = textColor
            }
        }
        func styleSpecial(_ b: KeyButton?, title: String? = nil,
                          fontSize: CGFloat = 16) {
            guard let b else { return }
            if let title { b.setTitle(title, for: .normal) }
            b.titleLabel?.font = .systemFont(ofSize: fontSize)
            b.normalBackground = emojiSpecialKeyColor
            b.highlightedBackground = keyColor
            b.backgroundColor = emojiSpecialKeyColor
            b.setTitleColor(textColor, for: .normal)
            b.tintColor = textColor
        }
        // Shift key: arrow on letters page (white when shift is
        // on, like iOS), #+= / 123 on the symbol pages.
        if let shiftKey = emojiSearchShiftKey {
            switch emojiSearchKeyboardMode {
            case .letters:
                shiftKey.setTitle(nil, for: .normal)
                shiftKey.setImage(UIImage(
                    systemName: emojiSearchShift ? "shift.fill" : "shift",
                    withConfiguration: UIImage.SymbolConfiguration(
                        pointSize: 19)), for: .normal)
                styleSpecial(shiftKey)
                if emojiSearchShift {
                    shiftKey.normalBackground = keyColor
                    shiftKey.backgroundColor = keyColor
                }
            case .numbers:
                shiftKey.setImage(nil, for: .normal)
                styleSpecial(shiftKey, title: "#+=", fontSize: 15)
            case .symbols:
                shiftKey.setImage(nil, for: .normal)
                styleSpecial(shiftKey, title: "123", fontSize: 15)
            }
        }
        styleSpecial(emojiSearchDeleteKey)
        emojiSearchDeleteKey?.setImage(UIImage(
            systemName: "delete.left",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 20)),
            for: .normal)
        styleSpecial(emojiSearchModeKey,
                     title: emojiSearchKeyboardMode == .letters ? "123" : "ABC")
        styleSpecial(emojiSearchReturnKey, title: "return")
        if let space = emojiSearchSpaceKey {
            space.setTitle("space", for: .normal)
            space.titleLabel?.font = .systemFont(ofSize: 16)
            space.normalBackground = keyColor
            space.highlightedBackground = emojiSpecialKeyColor
            space.backgroundColor = keyColor
            space.setTitleColor(textColor, for: .normal)
        }
    }

    private func emojiSearchKeyTapped(row: Int, col: Int) {
        let texts = emojiSearchRowText(row)
        guard texts.indices.contains(col) else { return }
        emojiSearchType(texts[col])
        // iOS shift is one-shot.
        if emojiSearchKeyboardMode == .letters, emojiSearchShift {
            emojiSearchShift = false
            refreshEmojiSearchKeys()
        }
    }

    private func emojiSearchShiftTapped() {
        switch emojiSearchKeyboardMode {
        case .letters: emojiSearchShift.toggle()
        case .numbers: emojiSearchKeyboardMode = .symbols
        case .symbols: emojiSearchKeyboardMode = .numbers
        }
        refreshEmojiSearchKeys()
    }

    private func emojiSearchModeTapped() {
        emojiSearchKeyboardMode =
            emojiSearchKeyboardMode == .letters ? .numbers : .letters
        emojiSearchShift = false
        refreshEmojiSearchKeys()
    }

    // MARK: Skin tones (long-press, like iOS)

    @objc private func emojiLongPressed(
        _ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let point = gesture.location(in: emojiCollection)
        guard let indexPath = emojiCollection.indexPathForItem(at: point)
        else { return }
        let emoji: String
        if emojiSearchActive {
            guard filteredEmojis.indices.contains(indexPath.item)
            else { return }
            emoji = filteredEmojis[indexPath.item]
        } else {
            guard emojiCategories.indices.contains(indexPath.section),
                  emojiCategories[indexPath.section].emojis
                    .indices.contains(indexPath.item) else { return }
            emoji = emojiCategories[indexPath.section].emojis[indexPath.item]
        }
        let variants = skinToneVariants(for: emoji)
        guard variants.count > 1, let strip = emojiSkinToneStrip
        else { return }
        feedback()
        strip.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for variant in variants {
            let b = UIButton(type: .system)
            b.setTitle(variant, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 32)
            b.widthAnchor.constraint(equalToConstant: 46).isActive = true
            b.heightAnchor.constraint(equalToConstant: 46).isActive = true
            b.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                self.emojiSkinToneStrip?.isHidden = true
                self.editGeneration += 1
                self.textDocumentProxy.insertText(variant)
                self.feedback()
                self.rememberEmoji(variant)
                self.clearSuggestionsIfNeeded()
            }, for: .touchUpInside)
            strip.addArrangedSubview(b)
        }
        strip.isHidden = false
        emojiContainer.bringSubviewToFront(strip)
    }

    /// Base + 5 skin tones for person/hand emojis, [] when the
    /// emoji has no tone variants on iOS (faces, objects,
    /// multi-person families/couples).
    private func skinToneVariants(for emoji: String) -> [String] {
        var scalars = Array(emoji.unicodeScalars)
        guard let first = scalars.first else { return [] }
        // Multi-person sequences (families, couples) have
        // per-person tones on iOS; a single modifier would be
        // wrong, so leave those alone.
        let personBases: Set<UInt32> = [0x1F466, 0x1F467, 0x1F468,
            0x1F469, 0x1F9D1, 0x1F9D2]
        if scalars.filter({ personBases.contains($0.value) }).count > 1 {
            return []
        }
        let v = first.value
        let supported =
            v == 0x261D || v == 0x26F9 || (0x270A...0x270D).contains(v)
            || v == 0x1F385 || (0x1F3C2...0x1F3CC).contains(v)
            || v == 0x1F442 || v == 0x1F443
            || (0x1F446...0x1F450).contains(v) || v == 0x1F4AA
            || (0x1F466...0x1F487).contains(v)
            || (0x1F574...0x1F57A).contains(v) || v == 0x1F590
            || (0x1F595...0x1F596).contains(v)
            || (0x1F645...0x1F64F).contains(v) || v == 0x1F6A3
            || (0x1F6B4...0x1F6B6).contains(v) || v == 0x1F6C0
            || (0x1F918...0x1F91F).contains(v) || v == 0x1F926
            || (0x1F930...0x1F939).contains(v)
            || (0x1F93C...0x1F945).contains(v)
            || (0x1F94B...0x1F94C).contains(v)
            || (0x1F9B5...0x1F9B6).contains(v) || v == 0x1F9BB
            || v == 0x1F9CF || (0x1F9D1...0x1F9DD).contains(v)
            || (0x1FAF1...0x1FAF6).contains(v)
            || v == 0x1F90C || v == 0x1F90F || v == 0x1FAF0
            || v == 0x1FAC5 || v == 0x1F9CC
        // Broad ranges above also contain objects/faces with
        // no tone variants (medal, alien, sunglasses, family):
        // offering tones there inserts a loose modifier.
        let unsupported: Set<UInt32> = [
            0x1F3C5, 0x1F3C6, 0x1F3C8, 0x1F3C9,
            0x1F46A, 0x1F46B, 0x1F46C, 0x1F46D,
            0x1F479, 0x1F47A, 0x1F47B, 0x1F47D,
            0x1F47E, 0x1F47F, 0x1F480, 0x1F484,
            0x1F576, 0x1F577, 0x1F578, 0x1F579, 0x1F945]
        guard supported, !unsupported.contains(v) else { return [] }
        // Strip any existing tone / variation selector after
        // the base so variants are built from the plain emoji.
        scalars.removeAll { (0x1F3FB...0x1F3FF).contains($0.value) }
        if scalars.count > 1, scalars[1].value == 0xFE0F {
            scalars.remove(at: 1)
        }
        var base = ""
        base.unicodeScalars.append(contentsOf: scalars)
        var result = [base]
        for tone: UInt32 in [0x1F3FB, 0x1F3FC, 0x1F3FD, 0x1F3FE, 0x1F3FF] {
            guard let modifier = UnicodeScalar(tone) else { continue }
            var variant = ""
            variant.unicodeScalars.append(scalars[0])
            variant.unicodeScalars.append(modifier)
            if scalars.count > 1 {
                variant.unicodeScalars.append(contentsOf: scalars.dropFirst())
            }
            result.append(variant)
        }
        return result
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        // Only the search-field tap has this delegate. Touches on
        // the clear (x) button inside the field belong to the
        // button alone (see buildEmojiContainer).
        guard let clear = emojiSearchClearButton,
              let touched = touch.view else { return true }
        return !touched.isDescendant(of: clear)
    }

    @objc private func emojiSearchFieldTapped() {
        feedback()
        if emojiSearchTyping { return }
        emojiSkinToneStrip?.isHidden = true
        emojiSearchKeyboardMode = .letters
        emojiSearchShift = false
        refreshEmojiSearchKeys()
        emojiSearchTyping = true
        buildEmojiSearchIndexIfNeeded()
        updateEmojiSearchUI()
        applyEmojiSearchFilter()
    }

    private func emojiSearchType(_ text: String) {
        if text.isEmpty { return }
        if text == " ", emojiSearchQuery.isEmpty
            || emojiSearchQuery.hasSuffix(" ") { return }
        emojiSearchQuery += text
        updateEmojiSearchUI()
        applyEmojiSearchFilter()
    }

    private func emojiSearchDelete() {
        guard !emojiSearchQuery.isEmpty else { return }
        emojiSearchQuery.removeLast()
        updateEmojiSearchUI()
        applyEmojiSearchFilter()
    }

    @objc private func emojiSearchDeleteHeld(
        _ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            stopDeleteTimer()
            deleteTimer = Timer.scheduledTimer(
                withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                self?.emojiSearchDelete()
            }
        case .ended, .cancelled, .failed:
            stopDeleteTimer()
        default:
            break
        }
    }

    private func emojiSearchClearTapped() {
        feedback()
        if emojiSearchTyping {
            emojiSearchQuery = ""
            updateEmojiSearchUI()
            applyEmojiSearchFilter()
        } else {
            resetEmojiSearch(reload: true)
        }
    }

    /// Done: hide letter keys, show the full filtered grid.
    /// With an empty query there is nothing to show, so exit.
    private func emojiSearchDone() {
        if emojiSearchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
            resetEmojiSearch(reload: true)
            return
        }
        emojiSearchTyping = false
        updateEmojiSearchUI()
        applyEmojiSearchFilter()
        emojiCollection.setContentOffset(.zero, animated: false)
    }

    private func resetEmojiSearch(reload: Bool) {
        let wasActive = emojiSearchActive
        emojiSearchTyping = false
        emojiSearchKeyboardMode = .letters
        emojiSearchShift = false
        emojiSkinToneStrip?.isHidden = true
        emojiSearchQuery = ""
        filteredEmojis = []
        updateEmojiSearchUI()
        if reload, wasActive {
            // Rebuild tabs too: emojis used during search change
            // Frequently Used, which the cached categories miss.
            buildEmojiPanel()
        }
    }

    private func updateEmojiSearchUI() {
        let active = emojiSearchActive
        // Cancel slides in/out with the field resizing, like iOS.
        if let cancel = emojiSearchCancelButton,
           cancel.isHidden == active {
            UIView.animate(withDuration: 0.25) {
                cancel.isHidden = !active
                self.emojiContainer.layoutIfNeeded()
            }
        }
        emojiSearchClearButton?.isHidden = emojiSearchQuery.isEmpty
        if emojiSearchQuery.isEmpty {
            // Active + empty: placeholder gone, caret only.
            // Inactive: centred "Search Emoji" placeholder.
            emojiSearchLabel?.text = emojiSearchTyping ? "" : "Search Emoji"
            emojiSearchLabel?.textColor = .secondaryLabel
        } else {
            emojiSearchLabel?.text = emojiSearchQuery
            emojiSearchLabel?.textColor = textColor
        }
        // Centred placeholder only when inactive and empty;
        // otherwise icon + text sit at the left of the pill.
        let centred = !active && emojiSearchQuery.isEmpty
        emojiSearchLabelCentered?.isActive = centred
        emojiSearchIconLeading?.isActive = !centred
        // Blinking caret while typing.
        if let caret = emojiSearchCaret {
            caret.isHidden = !emojiSearchTyping
            if emojiSearchTyping {
                if caret.layer.animation(forKey: "caretBlink") == nil {
                    let blink = CABasicAnimation(keyPath: "opacity")
                    blink.fromValue = 1
                    blink.toValue = 0
                    blink.duration = 0.55
                    blink.autoreverses = true
                    blink.repeatCount = .infinity
                    caret.layer.add(blink, forKey: "caretBlink")
                }
            } else {
                caret.layer.removeAllAnimations()
                caret.alpha = 1
            }
        }
        emojiSearchKeys?.isHidden = !emojiSearchTyping
        emojiBottomBar?.isHidden = emojiSearchTyping
        // Category tabs make no sense over search results.
        emojiTabButtons.forEach { $0.isEnabled = !active }
        emojiTabStack.alpha = active ? 0.35 : 1
        refreshEmojiTabAppearance()
        // Typing: suggestion bar hides, panel grows by the same
        // amount, so the keyboard top edge never jumps. The
        // results become one horizontal strip above the search
        // keyboard; Done/Cancel restores the vertical grid.
        suggestionStack.isHidden = emojiSearchTyping
        emojiContainerHeight?.constant = emojiSearchTyping
            ? Self.keysAreaHeight + 41 : Self.keysAreaHeight
        emojiCollectionBottomToBar?.isActive = !emojiSearchTyping
        emojiCollectionBottomToSearchKeys?.isActive = emojiSearchTyping
        if let layout = emojiCollection?.collectionViewLayout
            as? UICollectionViewFlowLayout {
            let direction: UICollectionView.ScrollDirection =
                emojiSearchTyping ? .horizontal : .vertical
            if layout.scrollDirection != direction {
                layout.scrollDirection = direction
                layout.sectionInset = emojiSearchTyping
                    ? UIEdgeInsets(top: 2, left: 10, bottom: 2, right: 10)
                    : UIEdgeInsets(top: 4, left: 8, bottom: 10, right: 8)
                layout.minimumInteritemSpacing = emojiSearchTyping ? 4 : 2
                layout.minimumLineSpacing = emojiSearchTyping ? 4 : 2
                layout.invalidateLayout()
            }
        }
        emojiNoResultsLabel?.isHidden = !(active
            && emojiSearchIndex != nil
            && filteredEmojis.isEmpty
            && !emojiSearchQuery.trimmingCharacters(
                in: .whitespaces).isEmpty)
    }

    private func buildEmojiSearchIndexIfNeeded() {
        guard emojiSearchIndex == nil, !emojiSearchIndexBuilding else { return }
        emojiSearchIndexBuilding = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var seen = Set<String>()
            var index: [(emoji: String, text: String, words: [String])] = []
            for category in EmojiData.categories {
                for emoji in category.emojis where seen.insert(emoji).inserted {
                    let raw = emoji.applyingTransform(
                        .toUnicodeName, reverse: false) ?? emoji
                    let name = raw
                        .replacingOccurrences(of: "\\N{", with: " ")
                        .replacingOccurrences(of: "}", with: " ")
                        .replacingOccurrences(of: "-", with: " ")
                        .lowercased()
                    // A country flag's Unicode name is only its
                    // regional-indicator letters ("...letter i
                    // ...letter n"), so "india" could never
                    // match it. Tag flags with their country
                    // code for the synonym table below.
                    var extra = ""
                    let scalars = Array(emoji.unicodeScalars)
                    if scalars.count == 2,
                       scalars.allSatisfy({
                           (0x1F1E6...0x1F1FF).contains($0.value)
                       }) {
                        let letters = scalars.compactMap {
                            UnicodeScalar($0.value - 0x1F1E6 + 97)
                        }
                        if letters.count == 2 {
                            var code = ""
                            code.unicodeScalars.append(contentsOf: letters)
                            extra = " flag:" + code
                        }
                    }
                    let text = name + " " + category.name.lowercased() + extra
                    index.append((emoji, text,
                                  text.split(separator: " ").map(String.init)))
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.emojiSearchIndex = index
                self.emojiSearchIndexBuilding = false
                if self.emojiSearchActive { self.applyEmojiSearchFilter() }
            }
        }
    }

    private static let emojiSearchSynonyms: [String: [String]] = [
        // "party horn": older Unicode name of 🥳, so
        // "happy birthday" finds it under either name.
        "happy": ["smiling", "grinning", "joy", "partying",
                  "party horn"],
        "smile": ["smiling", "smile"],
        // ❤️ is "heavy black heart" in Unicode, never "red".
        "red": ["red", "heavy black heart"],
        "namaste": ["folded hands"],
        "diwali": ["diya", "sparkles", "fireworks"],
        "sad": ["crying", "disappointed", "pensive"],
        "laugh": ["joy", "grinning", "laughing"],
        "love": ["heart", "kissing", "smiling face with hearts"],
        "angry": ["angry", "rage", "pouting"],
        "cry": ["crying", "tear"],
        "cool": ["sunglasses", "smiling"],
        "party": ["party", "confetti", "balloon"],
        "birthday": ["birthday", "cake", "party"],
        "food": ["food", "pizza", "burger", "hamburger"],
        "cat": ["cat"], "dog": ["dog"], "fire": ["fire"],
        "money": ["money", "dollar", "banknote"],
        "sleep": ["sleep", "sleepy", "zzz"],
        "sick": ["sick", "mask", "thermometer"],
        "kiss": ["kiss", "kissing"],
        "thumbs": ["thumbs"], "ok": ["ok hand", "thumbs up"],
        "pray": ["folded hands", "pray"],
        "india": ["flag:in"], "flag": ["flag"],
        "flower": ["flower", "rose", "blossom"],
        "star": ["star"], "sun": ["sun"], "moon": ["moon"],
        "car": ["car", "automobile"], "phone": ["phone", "mobile"],
        "music": ["music", "musical", "guitar"],
        "football": ["soccer", "football"],
        "cricket": ["cricket"], "rain": ["rain", "umbrella"],
        "snow": ["snow", "snowman"], "hot": ["hot", "fire"],
        "cold": ["cold", "freezing", "snow"],
        "thank": ["folded hands"], "thanks": ["folded hands"],
        "please": ["folded hands"], "bye": ["waving hand"],
        "hello": ["waving hand"], "makeup": ["lipstick", "nail polish"],
        "bride": ["bride", "veil"], "wedding": ["bride", "ring", "church"],
        "tired": ["face with bags", "sleepy", "yawning"],
        "fingerprint": ["fingerprint"], "harp": ["harp"],
        "shovel": ["shovel"], "splatter": ["splatter", "paint"],
        "moose": ["moose"], "donkey": ["donkey"],
        "goose": ["goose"], "jellyfish": ["jellyfish"],
        "wing": ["wing"], "phoenix": ["phoenix"],
        "bubbles": ["bubbles"], "flute": ["flute"],
        "vegetable": ["root vegetable", "carrot"]
    ]

    private func applyEmojiSearchFilter() {
        guard emojiSearchActive else { return }
        let query = emojiSearchQuery
            .trimmingCharacters(in: .whitespaces).lowercased()
        if query.isEmpty {
            // Empty query while typing: recents, else first faces.
            let recents = recentEmojis()
            filteredEmojis = recents.isEmpty
                ? Array(EmojiData.categories.first?.emojis.prefix(48) ?? [])
                : recents
        } else if let index = emojiSearchIndex {
            let tokens = query.split(separator: " ").map(String.init)
            // Synonyms also match by prefix, so "hap"/"ind"/"nam"
            // already find happy/india/namaste while typing.
            func synonymTerms(for token: String) -> [String] {
                Self.emojiSearchSynonyms.flatMap { key, terms in
                    (key == token || (token.count >= 3
                                      && key.hasPrefix(token)))
                        ? terms : []
                }
            }
            // Once per token, not once per index entry: this
            // flatMap over the whole synonym table inside the
            // ~1,800-entry loop was the search-typing lag.
            let synonymSets = tokens.map { synonymTerms(for: $0) }
            var scored: [(score: Int, order: Int, emoji: String)] = []
            for (order, entry) in index.enumerated() {
                // Word-prefix match, not raw substring: substring
                // made "cat" match every flag ("regional
                // indiCATor") and "ok" match cook/look.
                func matches(_ term: String) -> Bool {
                    if term.contains(" ") || term.contains(":") {
                        return entry.text.contains(term)
                    }
                    return entry.words.contains { $0.hasPrefix(term) }
                }
                var score = 0
                var ok = true
                for (tokenIndex, token) in tokens.enumerated() {
                    if entry.emoji == token || entry.words.contains(token) {
                        score += 0 // exact word first
                    } else if matches(token) {
                        score += 1
                    } else if synonymSets[tokenIndex]
                        .contains(where: matches) {
                        score += 2
                    } else {
                        ok = false; break
                    }
                }
                if ok { scored.append((score, order, entry.emoji)) }
            }
            filteredEmojis = scored
                .sorted { ($0.score, $0.order) < ($1.score, $1.order) }
                .map { $0.emoji }
        } else {
            filteredEmojis = [] // index still building; refiltered on ready
        }
        emojiCollection.reloadData()
        emojiCollection.setContentOffset(.zero, animated: false)
        updateEmojiSearchUI()
    }

    private func recentEmojis() -> [String] {
        // Extension-local defaults first: always works, even when
        // Sideloadly strips the App Group.
        UserDefaults.standard.stringArray(forKey: Shared.Key.recentEmojis)
            ?? Shared.defaults.stringArray(forKey: Shared.Key.recentEmojis)
            ?? []
    }

    private func rememberEmoji(_ emoji: String) {
        var recents = recentEmojis().filter { $0 != emoji }
        recents.insert(emoji, at: 0)
        let trimmed = Array(recents.prefix(32))
        UserDefaults.standard.set(trimmed, forKey: Shared.Key.recentEmojis)
        Shared.defaults.set(trimmed, forKey: Shared.Key.recentEmojis)
    }

    // MARK: In-keyboard settings
    //
    // These toggles always work, even if the sideload signer broke the
    // App Group between the main app and this extension (then app
    // Settings cannot reach the keyboard). Writes go through
    // Shared.setBool: shared suite + local copy, newest wins.

    @objc private func settingsTapped() {
        feedback()
        if panel == .settings {
            returnToKeys(); return
        }
        buildSettingsPanel()
        showPanel(.settings, animated: true)
    }

    private func buildSettingsPanel() {
        clearPanel()
        setPanelHeader(title: "Settings", trailingText: nil)
        addThemeRow()
        addSettingRow(title: "Auto spell change after space",
                      isOn: Shared.autoCorrectEnabled,
                      key: Shared.Key.autoCorrect)
        addSettingRow(title: "Haptic touch",
                      isOn: Shared.hapticsEnabled,
                      key: Shared.Key.haptics)
        addSettingRow(title: "Key click sound",
                      isOn: Shared.keySoundEnabled,
                      key: Shared.Key.keySound)
        // Language toggles live here too: main-app toggles cannot
        // reach the keyboard when the signer strips the App Group.
        addSettingRow(title: "ગુજરાતી (Gujarati)",
                      isOn: Shared.isLanguageEnabled(.gujarati),
                      key: KeyboardLanguage.gujarati.settingsKey) { [weak self] on in
            self?.languageSettingChanged(.gujarati, enabled: on)
        }
        addSettingRow(title: "हिन्दी (Hindi)",
                      isOn: Shared.isLanguageEnabled(.hindi),
                      key: KeyboardLanguage.hindi.settingsKey) { [weak self] on in
            self?.languageSettingChanged(.hindi, enabled: on)
        }
        if !Shared.appGroupAvailable {
            addPanelTitle("Settings changed here apply immediately.")
        }
    }

    /// Theme cycle inside the keyboard: the main-app theme picker
    /// cannot reach here when the signer strips the App Group.
    private func addThemeRow() {
        let card = makePanelCard()
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = 10
        row.alignment = .center
        row.isLayoutMarginsRelativeArrangement = true
        row.layoutMargins = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            row.topAnchor.constraint(equalTo: card.topAnchor),
            row.bottomAnchor.constraint(equalTo: card.bottomAnchor)
        ])
        let label = UILabel()
        label.text = "Theme"
        label.font = .systemFont(ofSize: 16)
        label.textColor = textColor
        row.addArrangedSubview(label)
        let value = UIButton(type: .system)
        let names = ["auto": "Auto", "light": "Light", "dark": "Dark"]
        value.setTitle(names[Shared.themeValue] ?? "Auto", for: .normal)
        value.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        value.setTitleColor(accent, for: .normal)
        value.setContentHuggingPriority(.required, for: .horizontal)
        value.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.feedback()
            let order = ["auto", "light", "dark"]
            let next = order[((order.firstIndex(of: Shared.themeValue) ?? 0)
                              + 1) % order.count]
            Shared.setTheme(next)
            self.refreshCachedSettings()
            self.rebuildKeys()
            self.updateSuggestions()
            self.refreshEmojiPanelColours()
            self.buildSettingsPanel()
        }, for: .touchUpInside)
        row.addArrangedSubview(value)
        card.heightAnchor.constraint(greaterThanOrEqualToConstant: 56).isActive = true
        panelStack.addArrangedSubview(card)
    }

    private func languageSettingChanged(_ lang: KeyboardLanguage,
                                        enabled: Bool) {
        // Turning off the language in use falls back to English;
        // returnToKeys rebuilds because the signature changes.
        if !enabled, language == lang {
            language = .english
            Shared.selectedLanguage = .english
            shift = .off
        }
    }

    private func addSettingRow(title: String, isOn: Bool, key: String,
                               onChange: ((Bool) -> Void)? = nil) {
        let card = makePanelCard()
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = 10
        row.alignment = .center
        row.isLayoutMarginsRelativeArrangement = true
        row.layoutMargins = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            row.topAnchor.constraint(equalTo: card.topAnchor),
            row.bottomAnchor.constraint(equalTo: card.bottomAnchor)
        ])
        let label = UILabel()
        label.text = title
        label.font = .systemFont(ofSize: 16)
        label.textColor = textColor
        label.numberOfLines = 2
        row.addArrangedSubview(label)
        let toggle = UISwitch()
        toggle.isOn = isOn
        toggle.setContentHuggingPriority(.required, for: .horizontal)
        toggle.addAction(UIAction { [weak self] action in
            guard let sender = action.sender as? UISwitch else { return }
            Shared.setBool(sender.isOn, forKey: key)
            self?.refreshCachedSettings()
            onChange?(sender.isOn)
        }, for: .valueChanged)
        row.addArrangedSubview(toggle)
        card.heightAnchor.constraint(greaterThanOrEqualToConstant: 56).isActive = true
        panelStack.addArrangedSubview(card)
    }

    // MARK: Clipboard

    @objc private func clipboardTapped() {
        feedback()
        if panel == .clipboard {
            returnToKeys(); return
        }
        // Always open on All copies: leaving the panel on
        // Pinned made a freshly copied item look missing.
        clipboardTab = .all
        checkPasteboard()
        buildClipboardPanel()
        showPanel(.clipboard, animated: true)
    }

    private func buildClipboardTabs(allCount: Int, pinnedCount: Int) {
        clipboardTabStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        clipboardTabStack.backgroundColor = keyColor
        let tabs: [(ClipboardTab, String)] = [
            (.all, "All copies \(allCount)"),
            (.pinned, "📌 Pinned \(pinnedCount)")
        ]
        for (tab, title) in tabs {
            let b = UIButton(type: .system)
            b.setTitle(title, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
            let selected = clipboardTab == tab
            b.backgroundColor = selected ? accent : .clear
            b.setTitleColor(selected ? .white : textColor, for: .normal)
            b.layer.cornerRadius = 9
            b.accessibilityLabel = title
            b.accessibilityTraits = selected ? [.button, .selected] : [.button]
            b.addAction(UIAction { [weak self] _ in
                self?.feedback()
                self?.clipboardTab = tab
                self?.buildClipboardPanel()
            }, for: .touchUpInside)
            clipboardTabStack.addArrangedSubview(b)
        }
    }

    private func buildClipboardPanel(preserveScroll: Bool = false) {
        let savedOffset = panelScroll.contentOffset
        clearPanel()
        let allItems = ClipboardStore.load()
        let pinnedItems = allItems.filter { $0.pinned }
        buildClipboardTabs(allCount: allItems.count,
                           pinnedCount: pinnedItems.count)
        let items = clipboardTab == .pinned ? pinnedItems : allItems
        setPanelHeader(title: "Clipboard",
                       trailingText: "\(allItems.count)/\(ClipboardStore.maxItems)")

        if items.isEmpty {
            let card = makePanelCard()
            let stack = UIStackView()
            stack.axis = .vertical
            stack.alignment = .center
            stack.spacing = 6
            stack.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.centerXAnchor.constraint(equalTo: card.centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: card.centerYAnchor),
                stack.leadingAnchor.constraint(greaterThanOrEqualTo: card.leadingAnchor, constant: 16),
                stack.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -16)
            ])
            let icon = UILabel()
            icon.text = "📋"
            icon.font = .systemFont(ofSize: 34)
            icon.textAlignment = .center
            stack.addArrangedSubview(icon)
            let title = UILabel()
            title.text = clipboardTab == .pinned ? "No pinned copies" : "No copies yet"
            title.font = .systemFont(ofSize: 16, weight: .semibold)
            title.textColor = textColor
            title.textAlignment = .center
            stack.addArrangedSubview(title)
            let subtitle = UILabel()
            subtitle.text = clipboardTab == .pinned
                ? "Tap the pin on a copy to keep it here."
                : (hasFullAccess
                    ? "Copied text will appear here."
                    : "Turn on Allow Full Access for Harit Keyboard in Settings to capture copies.")
            subtitle.font = .systemFont(ofSize: 13)
            subtitle.textColor = .secondaryLabel
            subtitle.textAlignment = .center
            subtitle.numberOfLines = 2
            stack.addArrangedSubview(subtitle)
            card.heightAnchor.constraint(equalToConstant: 140).isActive = true
            panelStack.addArrangedSubview(card)
            if preserveScroll {
                panelScroll.setContentOffset(savedOffset, animated: false)
            }
            return
        }

        for item in items {
            let card = makePanelCard()
            let row = UIStackView()
            row.axis = .horizontal
            row.spacing = 8
            row.alignment = .center
            row.isLayoutMarginsRelativeArrangement = true
            row.layoutMargins = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 10)
            row.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(row)
            NSLayoutConstraint.activate([
                row.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                row.trailingAnchor.constraint(equalTo: card.trailingAnchor),
                row.topAnchor.constraint(equalTo: card.topAnchor),
                row.bottomAnchor.constraint(equalTo: card.bottomAnchor)
            ])

            let text = UILabel()
            // Display prefix only: measuring a 20k-char copy in
            // every card slowed panel open; paste uses full text.
            text.text = String(item.text.prefix(200))
            text.font = .systemFont(ofSize: 15)
            text.textColor = textColor
            text.numberOfLines = 2
            text.lineBreakMode = .byTruncatingTail
            text.setContentHuggingPriority(.defaultLow, for: .horizontal)
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            row.addArrangedSubview(text)

            let copy = makePanelIconButton(
                systemName: "doc.on.doc", tint: accent, label: "Copy again")
            copy.addAction(UIAction { [weak self, weak copy] _ in
                self?.feedback()
                UIPasteboard.general.string = item.text
                // Do not let checkPasteboard re-add this same copy.
                // Extension-local defaults: always persists, even if
                // the signer stripped the App Group.
                UserDefaults.standard.set(UIPasteboard.general.changeCount,
                                    forKey: Shared.Key.lastPasteboardChangeCount)
                let config = UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
                copy?.setImage(UIImage(systemName: "checkmark",
                                       withConfiguration: config), for: .normal)
                copy?.tintColor = .systemGreen
                copy?.accessibilityLabel = "Copied"
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self, weak copy] in
                    copy?.setImage(UIImage(systemName: "doc.on.doc",
                                           withConfiguration: config), for: .normal)
                    copy?.tintColor = self?.accent ?? .systemBlue
                    copy?.accessibilityLabel = "Copy again"
                }
            }, for: .touchUpInside)
            row.addArrangedSubview(copy)

            let pin = makePanelIconButton(
                systemName: item.pinned ? "pin.fill" : "pin",
                tint: item.pinned ? .systemOrange : .secondaryLabel,
                label: item.pinned ? "Unpin copy" : "Pin copy")
            pin.addAction(UIAction { [weak self] _ in
                self?.feedback()
                _ = ClipboardStore.togglePin(id: item.id)
                self?.buildClipboardPanel(preserveScroll: true)
            }, for: .touchUpInside)
            row.addArrangedSubview(pin)

            let del = makePanelIconButton(
                systemName: "trash", tint: .systemRed, label: "Delete copy")
            del.addAction(UIAction { [weak self] _ in
                self?.feedback()
                _ = ClipboardStore.delete(id: item.id)
                self?.buildClipboardPanel(preserveScroll: true)
            }, for: .touchUpInside)
            row.addArrangedSubview(del)

            // Text-area tap pastes; copy/pin/delete keep own tap areas.
            let paste = UIButton(type: .system)
            paste.backgroundColor = .clear
            paste.accessibilityLabel =
                "Paste: \(String(item.text.prefix(200)))"
            paste.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(paste)
            NSLayoutConstraint.activate([
                paste.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                paste.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -154),
                paste.topAnchor.constraint(equalTo: card.topAnchor),
                paste.bottomAnchor.constraint(equalTo: card.bottomAnchor)
            ])
            paste.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                self.feedback()
                self.editGeneration += 1
                self.textDocumentProxy.insertText(item.text)
                self.returnToKeys()
                self.updateSuggestions()
            }, for: .touchUpInside)

            card.heightAnchor.constraint(greaterThanOrEqualToConstant: 56).isActive = true
            panelStack.addArrangedSubview(card)
        }
        // Pin/delete rebuild must not jump back to the top.
        if preserveScroll {
            DispatchQueue.main.async { [weak self] in
                self?.panelScroll.setContentOffset(savedOffset, animated: false)
            }
        }
    }

    /// Picks up newly copied text. Called ONLY from clipboardTapped,
    /// i.e. when the user explicitly opens the clipboard panel.
    /// Reading UIPasteboard.string at any other time (on appear, on a
    /// timer, on key press) makes iOS show the "Allow Paste" prompt
    /// repeatedly, and there is no "Paste from Other Apps" setting on
    /// this device to silence it. changeCount does not prompt, so it
    /// gates the single read: same copy = no read = no prompt.
    /// Trade-off: only the latest copy is captured, on panel open.
    private func checkPasteboard() {
        // Without Full Access a keyboard cannot read the pasteboard;
        // don't even try (the read would just return nil).
        guard hasFullAccess else { return }
        let pasteboard = UIPasteboard.general
        let count = pasteboard.changeCount
        // Extension-local defaults, not the App Group suite: if the
        // signer stripped the App Group, suite writes may not persist,
        // the stored count never advances, and every check re-reads
        // the pasteboard and re-prompts.
        let last = UserDefaults.standard.integer(
            forKey: Shared.Key.lastPasteboardChangeCount)
        guard count != last else { return }
        // Record BEFORE reading: if the user taps "Don't Allow",
        // string is nil but the count is already stored, so this
        // same copy never prompts again.
        UserDefaults.standard.set(count,
            forKey: Shared.Key.lastPasteboardChangeCount)
        // hasStrings is metadata (no prompt): a copied photo or
        // file must not trigger Allow Paste for a nil string.
        if pasteboard.hasStrings,
           let text = pasteboard.string, !text.isEmpty {
            ClipboardStore.add(text)
        }
    }

    // MARK: - Spell check (corrections only, no next-word prediction)

    private struct WordContext {
        let word: String
        let isPrevious: Bool   // word already followed by whitespace
        // Exact whitespace after the word: spaces, but also Return,
        // tab or non-breaking space. Counting only spaces made
        // "teh\n" delete into the word itself ("tthe").
        let trailingWhitespace: String
        // Punctuation after the word, e.g. "," in "teh,". It must
        // be deleted and re-inserted around the replacement, or
        // replaceWord deletes the wrong characters ("teh," would
        // become "tthe").
        let trailingPunctuation: String
    }

    private func currentWordContext() -> WordContext? {
        guard let before = textDocumentProxy.documentContextBeforeInput, !before.isEmpty else { return nil }
        let trailingCount = before.reversed().prefix {
            $0 == " " || $0 == "\n" || $0 == "\t" || $0 == "\u{00A0}"
        }.count
        let trailingWhitespace = String(before.suffix(trailingCount))
        // Scan backwards for the last token only. Splitting the
        // whole document into every word on each space made the
        // space key hitch in long messages/notes.
        let trimmed = before.dropLast(trailingWhitespace.count)
        var tokenStart = trimmed.endIndex
        while tokenStart > trimmed.startIndex {
            let prev = trimmed.index(before: tokenStart)
            if trimmed[prev].isWhitespace || trimmed[prev].isNewline { break }
            tokenStart = prev
        }
        let token = String(trimmed[tokenStart...])
        guard !token.isEmpty else { return nil }
        let word = token.trimmingCharacters(in: CharacterSet.punctuationCharacters)
        guard !word.isEmpty else { return nil }
        var trailingPunctuation = ""
        for character in token.reversed() {
            let isPunctuation = character.unicodeScalars.allSatisfy {
                CharacterSet.punctuationCharacters.contains($0)
            }
            guard isPunctuation else { break }
            trailingPunctuation = String(character) + trailingPunctuation
        }
        return WordContext(word: word, isPrevious: !trailingWhitespace.isEmpty,
                           trailingWhitespace: trailingWhitespace,
                           trailingPunctuation: trailingPunctuation)
    }

    private func checkerAvailable(_ checker: String) -> Bool {
        if let cached = checkerAvailableCache[checker] { return cached }
        let available = SpellChecker.checkerAvailable(checker)
        checkerAvailableCache[checker] = available
        return available
    }

    private func isCorrectCached(_ word: String, checker: String) -> Bool {
        let key = checker + "|" + word
        if let cached = correctCache[key] { return cached }
        let correct = SpellChecker.isCorrect(word, language: checker)
        if correctCache.count > 300 { correctCache.removeAll() }
        correctCache[key] = correct
        return correct
    }

    private func guessesCached(_ word: String, checker: String,
                               assumeMisspelled: Bool = false) -> [String] {
        let key = checker + "|" + word
        if let cached = guessesCache[key] { return cached }
        let guesses = SpellChecker.guesses(for: word, limit: 3, language: checker,
                                           assumeMisspelled: assumeMisspelled)
        if guessesCache.count > 300 { guessesCache.removeAll() }
        guessesCache[key] = guesses
        return guesses
    }

    /// Emails, URLs, codes and words with digits must never be
    /// "corrected" (auto-change on space could corrupt them).
    private func isCheckableWord(_ word: String) -> Bool {
        // Length cap: a pasted huge token must not run the
        // checker synchronously on the space key.
        guard word.count > 1, word.count <= 64 else { return false }
        // Letters, combining marks (Gujarati/Hindi matras),
        // apostrophe and hyphen only. A token with anything
        // else attached ("$teh", "hello,world", "teh😀") is
        // not one word: checking it could replace the whole
        // token and delete the symbol or second word.
        return word.unicodeScalars.allSatisfy { scalar in
            CharacterSet.letters.contains(scalar)
                || CharacterSet.nonBaseCharacters.contains(scalar)
                || scalar == "'" || scalar == "-"
        }
    }

    private func correction(for word: String) -> String? {
        guard isCheckableWord(word),
              let checker = language.checkerLanguage,
              checkerAvailable(checker),
              !isCorrectCached(word, checker: checker) else { return nil }
        return guessesCached(word, checker: checker,
                             assumeMisspelled: true).first
    }

    // MARK: Suggestion bar rendering
    //
    // A keyboard extension cannot red-underline text inside
    // another app (the host app owns its text view), so the
    // wrong word is shown red-underlined in the bar itself:
    // [ teh̲ ] [ the ] [ alternative ]. Tap the wrong word to
    // keep it, tap a correction to replace it.

    /// Reset one slot to its plain visible-card look.
    private func resetSlot(_ b: UIButton) {
        b.setAttributedTitle(nil, for: .normal)
        b.setTitle(nil, for: .normal)
        b.isEnabled = false
        b.backgroundColor = keyColor
        b.layer.borderWidth = 0.5
        b.layer.borderColor = UIColor.separator.cgColor
        b.setTitleColor(textColor, for: .normal)
        b.setTitleColor(.secondaryLabel, for: .disabled)
        b.accessibilityLabel = nil
    }

    private func repaintBarCards() {
        for b in [fixAllButton, clipboardButton, settingsButton] {
            b.backgroundColor = keyColor
            b.layer.borderColor = UIColor.separator.cgColor
        }
    }

    /// Empty state: 3 blank empty cards, no placeholder text,
    /// so the bar stays clean while typing. Corrections fill
    /// the slots only after a completed word.
    private func renderSuggestionPlaceholder() {
        guard suggestionButtons.count == 3 else { return }
        suggestionContext = nil
        suggestionReplacements = [nil, nil, nil]
        lastSuggestionSignature = nil
        suggestionBarIsPlaceholder = true
        // Fix all keeps its slot in every language (dimmed when
        // unavailable) so the bar layout never jumps.
        fixAllButton.isEnabled = (language == .english)
        fixAllButton.alpha = (language == .english) ? 1 : 0.35
        repaintBarCards()
        for b in suggestionButtons {
            resetSlot(b) // blank card, no title
        }
    }

    /// Cheap clear used while typing/deleting: no checker, and
    /// a no-op once the placeholder is already showing, so it
    /// adds zero work to the keypress path.
    private func clearSuggestionsIfNeeded() {
        guard !suggestionBarIsPlaceholder else { return }
        renderSuggestionPlaceholder()
    }

    private func replaceWord(_ ctx: WordContext, with replacement: String) {
        editGeneration += 1
        // Leading punctuation (e.g. "(" in "(teh") is left in
        // place; trailing punctuation and whitespace are restored
        // verbatim, so a Return after the word survives the fix.
        let deleteCount = ctx.word.count + ctx.trailingPunctuation.count
            + ctx.trailingWhitespace.count
        for _ in 0..<deleteCount { textDocumentProxy.deleteBackward() }
        textDocumentProxy.insertText(replacement)
        if !ctx.trailingPunctuation.isEmpty {
            textDocumentProxy.insertText(ctx.trailingPunctuation)
        }
        if !ctx.trailingWhitespace.isEmpty {
            textDocumentProxy.insertText(ctx.trailingWhitespace)
        }
    }

    /// Completed-word check ONLY. Callers: space, punctuation,
    /// return, Fix all, and repaint points (appear / language /
    /// theme / symbols) where this still refuses to check a
    /// word that is still being typed.
    private func updateSuggestions() {
        guard suggestionButtons.count == 3 else { return }
        fixAllButton.isEnabled = (language == .english)
        fixAllButton.alpha = (language == .english) ? 1 : 0.35
        guard let checker = language.checkerLanguage,
              checkerAvailable(checker),
              let ctx = currentWordContext(),
              // The minimum-spell-check rule: a word counts as
              // written only once whitespace or punctuation
              // follows it.
              ctx.isPrevious || !ctx.trailingPunctuation.isEmpty,
              isCheckableWord(ctx.word)
        else {
            renderSuggestionPlaceholder()
            return
        }
        // Same completed word as last check: skip the checker.
        let signature = checker + "|" + ctx.word + "|"
            + ctx.trailingPunctuation + "|" + ctx.trailingWhitespace
        guard signature != lastSuggestionSignature
                || suggestionBarIsPlaceholder else { return }
        lastSuggestionSignature = signature
        suggestionContext = ctx
        suggestionReplacements = [nil, nil, nil]
        suggestionBarIsPlaceholder = false
        for b in suggestionButtons { resetSlot(b) }
        repaintBarCards()

        if isCorrectCached(ctx.word, checker: checker) {
            suggestionButtons[0].setTitle(nil, for: .normal)
            suggestionButtons[1].setTitle("✓ \(ctx.word)", for: .normal)
            suggestionButtons[1].setTitleColor(.secondaryLabel, for: .normal)
            suggestionButtons[1].setTitleColor(.secondaryLabel, for: .disabled)
            suggestionButtons[2].setTitle(nil, for: .normal)
            return
        }

        let guesses = guessesCached(ctx.word, checker: checker, assumeMisspelled: true)
        guard !guesses.isEmpty else {
            // Wrong but no guess: still flag it red-underlined.
            showWrongWord(ctx.word)
            suggestionButtons[1].setTitle("No fix", for: .normal)
            suggestionButtons[2].setTitle(nil, for: .normal)
            return
        }
        showWrongWord(ctx.word)
        // Centre = best correction (highlighted), right = next.
        let centre = suggestionButtons[1]
        centre.setTitle(guesses[0], for: .normal)
        centre.isEnabled = true
        centre.setTitleColor(.white, for: .normal)
        centre.backgroundColor = accent
        centre.layer.borderWidth = 0
        centre.accessibilityLabel = "Replace \(ctx.word) with \(guesses[0])"
        suggestionReplacements[1] = guesses[0]
        if guesses.count > 1 {
            let right = suggestionButtons[2]
            right.setTitle(guesses[1], for: .normal)
            right.isEnabled = true
            right.setTitleColor(textColor, for: .normal)
            right.accessibilityLabel = "Replace \(ctx.word) with \(guesses[1])"
            suggestionReplacements[2] = guesses[1]
        } else {
            suggestionButtons[2].setTitle(nil, for: .normal)
        }
    }

    /// Left slot: the wrong word, red + underlined, tap to keep.
    private func showWrongWord(_ word: String) {
        let b = suggestionButtons[0]
        b.setTitle(nil, for: .normal)
        b.setAttributedTitle(NSAttributedString(
            string: word,
            attributes: [
                .foregroundColor: UIColor.systemRed,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .underlineColor: UIColor.systemRed,
                .font: UIFont.systemFont(ofSize: 16)
            ]), for: .normal)
        b.isEnabled = true
        b.accessibilityLabel = "Keep \(word)"
    }

    @objc private func suggestionTapped(_ sender: UIButton) {
        // With a selection in the host app, deleteBackward would
        // delete the selection first and corrupt the text.
        guard (textDocumentProxy.selectedText ?? "").isEmpty else {
            renderSuggestionPlaceholder()
            return
        }
        guard let ctx = suggestionContext else { return }
        // Validate: the document must still end with the exact
        // completed word we checked (cursor may have moved, or
        // typing continued). Never replace a different word.
        guard let now = currentWordContext(),
              now.word == ctx.word,
              now.trailingPunctuation == ctx.trailingPunctuation,
              now.trailingWhitespace == ctx.trailingWhitespace
        else {
            renderSuggestionPlaceholder()
            return
        }
        feedback()
        if sender.tag == 0 {
            // Tap wrong word = keep it as written.
            renderSuggestionPlaceholder()
            return
        }
        guard sender.tag < suggestionReplacements.count,
              let replacement = suggestionReplacements[sender.tag]
        else { return }
        replaceWord(ctx, with: replacement)
        // Replacement is now the completed word; show its ✓.
        lastSuggestionSignature = nil
        updateSuggestions()
    }

    @objc private func fixAllTapped() {
        guard (textDocumentProxy.selectedText ?? "").isEmpty else {
            renderSuggestionPlaceholder()
            return
        }
        feedback()
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        let after = textDocumentProxy.documentContextAfterInput ?? ""
        guard !before.isEmpty || !after.isEmpty else { return }
        editGeneration += 1
        let corrected = SpellChecker.correctText(before + after, language: "en_US")
        if corrected == before + after {
            renderSuggestionPlaceholder()
            suggestionBarIsPlaceholder = false
            suggestionButtons[1].setTitle("✓ Correct", for: .normal)
            return
        }
        // Cursor belongs after the corrected "before" text.
        // Using -after.count lands wrong when corrections in the
        // after-text change its length.
        let correctedBeforeCount = after.isEmpty
            ? corrected.count
            : SpellChecker.correctText(before, language: "en_US").count
        // Move to the end of the after-text and delete BOTH
        // sides before inserting, otherwise the original
        // after-text stays and is duplicated ("Hello worldwrld"
        // when the cursor was mid-sentence).
        if !after.isEmpty {
            textDocumentProxy.adjustTextPosition(
                byCharacterOffset: after.count)
        }
        for _ in 0..<(before.count + after.count) {
            textDocumentProxy.deleteBackward()
        }
        textDocumentProxy.insertText(corrected)
        if !after.isEmpty {
            textDocumentProxy.adjustTextPosition(
                byCharacterOffset: -(corrected.count - correctedBeforeCount))
        }
        // Feedback in the bar; next letter clears it cheaply.
        renderSuggestionPlaceholder()
        suggestionBarIsPlaceholder = false
        suggestionButtons[0].setTitle(nil, for: .normal)
        suggestionButtons[1].setTitle("✓ Fixed", for: .normal)
        suggestionButtons[2].setTitle(nil, for: .normal)
    }
}

// MARK: - Emoji cells

private final class EmojiCell: UICollectionViewCell {
    let label = UILabel()
    override func prepareForReuse() {
        super.prepareForReuse()
        label.text = nil
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        // No shadow/border on cells: plain reused label keeps
        // emoji scrolling smooth.
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        label.font = .systemFont(ofSize: 34)
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            label.topAnchor.constraint(equalTo: contentView.topAnchor),
            label.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class EmojiHeader: UICollectionReusableView {
    let label = UILabel()
    // Opaque backing so sticky headers never show emojis
    // bleeding through (the blurred-title look).
    let contentView = UIView()
    override func prepareForReuse() {
        super.prepareForReuse()
        label.text = nil
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        contentView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentView)
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        label.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(label)
        NSLayoutConstraint.activate([
            contentView.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: trailingAnchor),
            contentView.topAnchor.constraint(equalTo: topAnchor),
            contentView.bottomAnchor.constraint(equalTo: bottomAnchor),
            label.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            label.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// Full emoji set in Apple categories. Lists are space-separated
/// strings split at runtime to keep the source compact.
private enum EmojiData {
    struct Category { let name: String; let icon: String; let emojis: [String] }

    private static func list(_ text: String) -> [String] {
        text.split(separator: " ").map(String.init)
    }

    static let categories: [Category] = [

        Category(name: "Smileys & People", icon: "😀", emojis: list(
            "😀 😃 😄 😁 😆 😅 🤣 😂 🙂 🙃 🫠 😉 😊 😇 🥰 😍 🤩 😘 😗 ☺️ 😚 😙 🥲 😋 😛 😜 🤪 😝 🤑 🤗 🤭 🫢 🫣 🤫 🤔 🫡 🤐 🤨 😐 😑 😶 🫥 "
            + "😶‍🌫️ 😏 😒 🙄 😬 😮‍💨 🤥 🫨 🙂‍↔️ 🙂‍↕️ 😌 😔 😪 🤤 😴 😷 🤒 🤕 🤢 🤮 🤧 🥵 🥶 🥴 😵 😵‍💫 🤯 🤠 🥳 🥸 😎 🤓 🧐 😕 🫤 😟 "
            + "🙁 ☹️ 😮 😯 😲 😳 🥺 🥹 😦 😧 😨 😰 😥 😢 😭 😱 😖 😣 😞 😓 😩 😫 🥱 😤 😡 😠 🤬 😈 👿 💀 ☠️ 💩 🤡 👹 👺 👻 👽 👾 🤖 😺 😸 "
            + "😹 😻 😼 😽 🙀 😿 😾 🙈 🙉 🙊 💋 💌 💘 💝 💖 💗 💓 💞 💕 💟 ❣️ 💔 ❤️‍🔥 ❤️‍🩹 ❤️ 🩷 🧡 💛 💚 💙 🩵 💜 🤎 🖤 🩶 🤍 💯 💢 "
            + "💥 💫 💦 💨 🕳️ 💬 👁️‍🗨️ 🗨️ 🗯️ 💭 💤 👋 🤚 🖐️ ✋ 🖖 🫱 🫲 🫳 🫴 👌 🤌 🤏 ✌️ 🤞 🫰 🤟 🤘 🤙 👈 👉 👆 🖕 👇 ☝️ 🫵 👍 "
            + "👎 ✊ 👊 🤛 🤜 👏 🙌 🫶 👐 🤲 🤝 🙏 ✍️ 💅 🤳 💪 🦾 🦿 🦵 🦶 👂 🦻 👃 🧠 🫀 🫁 🦷 🦴 👀 👁️ 👅 👄 🫦 👶 👧 🧒 👦 👩 🧑 👨 "
            + "👩‍🦱 🧑‍🦱 👨‍🦱 👩‍🦰 🧑‍🦰 👨‍🦰 👱‍♀️ 👱 👱‍♂️ 👩‍🦳 🧑‍🦳 👨‍🦳 👩‍🦲 🧑‍🦲 👨‍🦲 🧔‍♀️ 🧔 🧔‍♂️ 👵 🧓 👴 👲 👳‍♀️ "
            + "👳 👳‍♂️ 🧕 👮‍♀️ 👮 👮‍♂️ 👷‍♀️ 👷 👷‍♂️ 💂‍♀️ 💂 💂‍♂️ 🕵️‍♀️ 🕵️ 🕵️‍♂️ 👩‍⚕️ 🧑‍⚕️ 👨‍⚕️ 👩‍🌾 🧑‍🌾 "
            + "👨‍🌾 👩‍🍳 🧑‍🍳 👨‍🍳 👩‍🎓 🧑‍🎓 👨‍🎓 👩‍🎤 🧑‍🎤 👨‍🎤 👩‍🏫 🧑‍🏫 👨‍🏫 👩‍🏭 🧑‍🏭 👨‍🏭 👩‍💻 🧑‍💻 👨‍💻 👩‍💼 🧑‍💼 "
            + "👨‍💼 👩‍🔧 🧑‍🔧 👨‍🔧 👩‍🔬 🧑‍🔬 👨‍🔬 👩‍🎨 🧑‍🎨 👨‍🎨 👩‍🚒 🧑‍🚒 👨‍🚒 👩‍✈️ 🧑‍✈️ 👨‍✈️ 👩‍🚀 🧑‍🚀 👨‍🚀 👩‍⚖️ "
            + "🧑‍⚖️ 👨‍⚖️ 👰‍♀️ 👰 👰‍♂️ 🤵‍♀️ 🤵 🤵‍♂️ 👸 🫅 🤴 🥷 🦸‍♀️ 🦸 🦸‍♂️ 🦹‍♀️ 🦹 🦹‍♂️ 🧙‍♀️ 🧙 🧙‍♂️ 🧚‍♀️ 🧚 "
            + "🧚‍♂️ 🧛‍♀️ 🧛 🧛‍♂️ 🧜‍♀️ 🧜 🧜‍♂️ 🧝‍♀️ 🧝 🧝‍♂️ 🧞‍♀️ 🧞 🧞‍♂️ 🧟‍♀️ 🧟 🧟‍♂️ 🧌 💆‍♀️ 💆 💆‍♂️ 💇‍♀️ "
            + "💇 💇‍♂️ 🚶‍♀️ 🚶 🚶‍♂️ 🧍‍♀️ 🧍 🧍‍♂️ 🧎‍♀️ 🧎 🧎‍♂️ 👩‍🦯 🧑‍🦯 👨‍🦯 👩‍🦼 🧑‍🦼 👨‍🦼 👩‍🦽 🧑‍🦽 👨‍🦽 🏃‍♀️ "
            + "🏃 🏃‍♂️ 💃 🕺 🕴️ 👯‍♀️ 👯 👯‍♂️ 🧖‍♀️ 🧖 🧖‍♂️ 🧗‍♀️ 🧗 🧗‍♂️ 🤺 🏇 ⛷️ 🏂 🏌️‍♀️ 🏌️ 🏌️‍♂️ 🏄‍♀️ 🏄 "
            + "🏄‍♂️ 🚣‍♀️ 🚣 🚣‍♂️ 🏊‍♀️ 🏊 🏊‍♂️ ⛹️‍♀️ ⛹️ ⛹️‍♂️ 🏋️‍♀️ 🏋️ 🏋️‍♂️ 🚴‍♀️ 🚴 🚴‍♂️ 🚵‍♀️ 🚵 🚵‍♂️ "
            + "🤸‍♀️ 🤸 🤸‍♂️ 🤼‍♀️ 🤼 🤼‍♂️ 🤽‍♀️ 🤽 🤽‍♂️ 🤾‍♀️ 🤾 🤾‍♂️ 🤹‍♀️ 🤹 🤹‍♂️ 🧘‍♀️ 🧘 🧘‍♂️ 🛀 🛌 👭 👫 👬 💏 "
            + "👩‍❤️‍👩 👨‍❤️‍👨 👩‍❤️‍👨 💑 👩‍❤️‍💋‍👩 👨‍❤️‍💋‍👨 👩‍❤️‍💋‍👨 👪 👨‍👩‍👦 👨‍👩‍👧 👨‍👩‍👧‍👦 👨‍👩‍👦‍👦 "
            + "👨‍👩‍👧‍👧 👨‍👨‍👦 👨‍👨‍👧 👨‍👨‍👧‍👦 👨‍👨‍👦‍👦 👨‍👨‍👧‍👧 👩‍👩‍👦 👩‍👩‍👧 👩‍👩‍👧‍👦 👩‍👩‍👦‍👦 👩‍👩‍👧‍👧 👨‍👦 "
            + "👨‍👦‍👦 👨‍👧 👨‍👧‍👦 👨‍👧‍👧 👩‍👦 👩‍👦‍👦 👩‍👧 👩‍👧‍👦 👩‍👧‍👧 🗣️ 👤 👥 🫂 👓 🕶️ 🥽 🥼 🦺 👔 👕 👖 🧣 🧤 🧥 🧦 👗 "
            + "👘 🥻 🩱 🩲 🩳 👙 👚 🪭 👛 👜 👝 🛍️ 🎒 🩴 👞 👟 🥾 🥿 👠 👡 🩰 👢 🪮 👑 👒 🎩 🎓 🧢 🪖 ⛑️ 📿 💄 💍 💎 🫩 🫆 🧑‍🧑‍🧒")),
        Category(name: "Animals & Nature", icon: "🐶", emojis: list(
            "🐶 🐱 🐭 🐹 🐰 🦊 🐻 🐼 🐻‍❄️ 🐨 🐯 🦁 🐮 🐷 🐽 🐸 🐵 🙈 🙉 🙊 🐒 🐔 🐧 🐦 🐤 🐣 🐥 🦆 🦅 🦉 🦇 🐺 🐗 🐴 🦄 🐝 🪱 🐛 🦋 🐌 🐞 🐜 "
            + "🪰 🪲 🪳 🦟 🦗 🕷️ 🕸️ 🦂 🐢 🐍 🦎 🦖 🦕 🐙 🦑 🦐 🦞 🦀 🐡 🐠 🐟 🐬 🐳 🐋 🦈 🦭 🐊 🐅 🐆 🦓 🦍 🦧 🦣 🐘 🦛 🦏 🐪 🐫 🦒 🦘 🦬 "
            + "🐃 🐂 🐄 🐎 🐖 🐏 🐑 🦙 🐐 🦌 🐕 🐩 🦮 🐕‍🦺 🐈 🐈‍⬛ 🪶 🐓 🦃 🦤 🦚 🦜 🦢 🦩 🕊️ 🐇 🦝 🦨 🦡 🦫 🦦 🦥 🐁 🐀 🐿️ 🦔 🐾 🐉 🐲 "
            + "🌵 🎄 🌲 🌳 🌴 🪵 🌱 🌿 ☘️ 🍀 🎍 🪴 🎋 🍃 🍂 🍁 🍄 🪨 🪹 🪺 🌾 💐 🌷 🌹 🥀 🌺 🌸 🌼 🌻 🪻 🪷 🌍 🌎 🌏 🌐 🗺️ 🗾 🧭 🏔️ ⛰️ "
            + "🌋 🗻 🏕️ 🏖️ 🏜️ 🏝️ 🏞️ 🌅 🌄 🌠 🎇 🎆 🌇 🌆 🏙️ 🌃 🌌 🌉 🌁 ⭐ 🌟 💫 ✨ ⚡ ☄️ 💥 🔥 🌪️ 🌈 ☀️ 🌤️ ⛅ 🌥️ ☁️ 🌦️ "
            + "🌧️ ⛈️ 🌩️ 🌨️ ❄️ ☃️ ⛄ 🌬️ 💨 💧 💦 ☔ ☂️ 🌊 🌫️ 🌔 🌕 🌖 🌗 🌘 🌑 🌒 🌓 🌙 🌚 🌛 🌜 🌝 🌞 🪐 🫎 🫏 🪽 🪿 🪼 🐦‍🔥 🫧 🪾")),
        Category(name: "Food & Drink", icon: "🍔", emojis: list(
            "🍏 🍎 🍐 🍊 🍋 🍋‍🟩 🍌 🍉 🍇 🍓 🫐 🍈 🍒 🍑 🥭 🍍 🥥 🥝 🍅 🍆 🥑 🥦 🥬 🥒 🌶️ 🫑 🌽 🥕 🫒 🧄 🧅 🥔 🍠 🫚 🫛 🍄‍🟫 🥜 🫘 🌰 🍞 🥐 "
            + "🥖 🫓 🥨 🥯 🥞 🧇 🧀 🍖 🍗 🥩 🥓 🍔 🍟 🍕 🌭 🥪 🌮 🌯 🫔 🥙 🧆 🥚 🍳 🥘 🍲 🫕 🥣 🥗 🍿 🧈 🧂 🥫 🍱 🍘 🍙 🍚 🍛 🍜 🍝 🍠 🍢 🍣 "
            + "🍤 🍥 🥮 🍡 🥟 🥠 🥡 🦪 🍦 🍧 🍨 🍩 🍪 🎂 🍰 🧁 🥧 🍫 🍬 🍭 🍮 🍯 🍼 🥛 ☕ 🫖 🍵 🧃 🥤 🧋 🍶 🍺 🍻 🥂 🍷 🥃 🍸 🍹 🧉 🍾 🧊 🥄 "
            + "🍴 🍽️ 🥢 🧂 🫜")),
        Category(name: "Activity", icon: "⚽", emojis: list(
            "⚽ 🏀 🏈 ⚾ 🥎 🎾 🏐 🏉 🥏 🎱 🪀 🏓 🏸 🏒 🏑 🥍 🏏 🪃 🥅 ⛳ 🪁 🏹 🎣 🤿 🥊 🥋 🎽 🛹 🛼 🛷 ⛸️ 🥌 🎿 ⛷️ 🏂 🪂 🏋️ 🤼 🤸 ⛹️ 🤾 "
            + "🏌️ 🏇 🧘 🏄 🏊 🚣 🧗 🚵 🚴 🏆 🥇 🥈 🥉 🏅 🎖️ 🏵️ 🎗️ 🎫 🎟️ 🎪 🤹 🎭 🩰 🎨 🎬 🎤 🎧 🎼 🎹 🥁 🪘 🎷 🎺 🪗 🎸 🪕 🎻 🎲 ♟️ "
            + "🎯 🎳 🎮 🎰 🧩 🪈 🪉")),
        Category(name: "Travel & Places", icon: "🚗", emojis: list(
            "🚗 🚕 🚙 🚌 🚎 🏎️ 🚓 🚑 🚒 🚐 🛻 🚚 🚛 🚜 🦽 🦼 🛴 🚲 🛵 🏍️ 🛺 🚨 🚔 🚍 🚘 🚖 🚡 🚠 🚟 🚃 🚋 🚞 🚝 🚄 🚅 🚈 🚂 🚆 🚇 🚊 🚉 ✈️ "
            + "🛫 🛬 🛩️ 💺 🛰️ 🚀 🛸 🚁 🛶 ⛵ 🚤 🛥️ 🛳️ ⛴️ 🚢 ⚓ 🪝 ⛽ 🚧 🚦 🚥 🛑 🚏 🗺️ 🗿 🗽 🗼 🏰 🏯 🏟️ 🎡 🎢 🎠 ⛲ ⛱️ 🏖️ 🏝️ "
            + "🏜️ 🌋 ⛰️ 🏔️ 🗻 🏕️ ⛺ 🏠 🏡 🏘️ 🏚️ 🏗️ 🏭 🏢 🏬 🏣 🏤 🏥 🏦 🏨 🏪 🏫 🏩 💒 🏛️ ⛪ 🕌 🕍 🛕 🕋 ⛩️ 🛤️ 🛣️ 🗾 🎑 🏞️ "
            + "🌅 🌄 🌠 🎇 🎆 🌇 🌆 🏙️ 🌃 🌌 🌉 🌁")),
        Category(name: "Objects", icon: "💡", emojis: list(
            "⌚ 📱 📲 💻 ⌨️ 🖥️ 🖨️ 🖱️ 🖲️ 🕹️ 🗜️ 💽 💾 💿 📀 📼 📷 📸 📹 🎥 📽️ 🎞️ 📞 ☎️ 📟 📠 📺 📻 🎙️ 🎚️ 🎛️ 🧭 ⏱️ ⏲️ ⏰ "
            + "🕰️ ⌛ ⏳ 📡 🔋 🪫 🔌 💡 🔦 🕯️ 🪔 🧯 🛢️ 💸 💵 💴 💶 💷 🪙 💰 💳 💎 ⚖️ 🪜 🧰 🪛 🔧 🔨 ⚒️ 🛠️ ⛏️ 🪚 🔩 ⚙️ 🪤 🧱 ⛓️ 🧲 "
            + "🔫 💣 🧨 🪓 🔪 🗡️ ⚔️ 🛡️ 🚬 ⚰️ 🪦 ⚱️ 🏺 🔮 📿 🧿 💈 ⚗️ 🔭 🔬 🕳️ 🩹 🩺 💊 💉 🩸 🧬 🦠 🧫 🧪 🌡️ 🧹 🪠 🧺 🧻 🚽 🚰 🚿 "
            + "🛁 🛀 🧼 🪥 🪒 🧽 🪣 🧴 🔑 🗝️ 🚪 🪑 🛋️ 🛏️ 🛌 🧸 🪆 🖼️ 🪞 🪟 🛍️ 🛒 🎁 🎈 🎏 🎀 🪄 🎊 🎉 🎎 🏮 🎐 🧧 ✉️ 📩 📨 📧 💌 📥 "
            + "📤 📦 🏷️ 📪 📫 📬 📭 📮 📯 📜 📃 📄 📑 🧾 📊 📈 📉 🗒️ 🗓️ 📆 📅 🗑️ 📇 🗃️ 🗳️ 🗄️ 📋 📁 📂 🗂️ 🗞️ 📰 📓 📔 📒 📕 📗 📘 "
            + "📙 📚 📖 🔖 🧷 🔗 📎 🖇️ 📐 📏 🧮 📌 📍 ✂️ 🖊️ 🖋️ ✒️ 🖌️ 🖍️ 📝 ✏️ 🔍 🔎 🔏 🔐 🔒 🔓 🪏 🫟 ⛓️‍💥")),
        Category(name: "Symbols", icon: "🔣", emojis: list(
            "❤️ 🧡 💛 💚 💙 💜 🖤 🤍 🤎 💔 ❣️ 💕 💞 💓 💗 💖 💘 💝 💟 ☮️ ✝️ ☪️ 🕉️ ☸️ ✡️ 🔯 🕎 ☯️ ☦️ 🛐 ⛎ ♈ ♉ ♊ ♋ ♌ ♍ ♎ "
            + "♏ ♐ ♑ ♒ ♓ ⛔ 📛 🚫 🚳 🚭 🚯 🚱 🚷 📵 🔞 ☢️ ☣️ ⬆️ ↗️ ➡️ ↘️ ⬇️ ↙️ ⬅️ ↖️ ↕️ ↔️ ↩️ ↪️ ⤴️ ⤵️ 🔃 🔄 🔙 "
            + "🔚 🔛 🔜 🔝 🛐 ⚛️ 🕉️ ✡️ ☸️ ☯️ ☦️ ☪️ ☮️ 🕎 🔯 ♈ ♉ ♊ ♋ ♌ ♍ ♎ ♏ ♐ ♑ ♒ ♓ ⛎ 🔀 🔁 🔂 ▶️ ⏩ ⏭️ ⏯️ ◀️ "
            + "⏪ ⏮️ 🔼 ⏫ 🔽 ⏬ ⏸️ ⏹️ ⏺️ ⏏️ 🎦 🔅 🔆 📶 📳 📴 ♀️ ♂️ ⚧️ ✖️ ➕ ➖ ➗ 🟰 ♾️ ‼️ ⁉️ ❓ ❔ ❕ ❗ 〰️ 💱 💲 ⚕️ "
            + "♻️ ⚜️ 🔱 📛 🔰 ⭕ ✅ ☑️ ✔️ ❌ ❎ ➰ ➿ 〽️ ✳️ ✴️ ❇️ ©️ ®️ ™️ 🔟 🔢 #️⃣ *️⃣ 0️⃣ 1️⃣ 2️⃣ 3️⃣ 4️⃣ "
            + "5️⃣ 6️⃣ 7️⃣ 8️⃣ 9️⃣ 🔠 🔡 🔤 🔣 🎵 🎶 ➕ ➖ ➗ ✖️ 🟰 💲 💱 🟥 🟧 🟨 🟩 🟦 🟪 ⬛ ⬜ 🟫 🔴 🟠 🟡 🟢 🔵 🟣 ⚫ ⚪ 🟤 🔺 "
            + "🔻 🔸 🔹 🔶 🔷 🔳 🔲 ▪️ ▫️ ◾ ◽ ◼️ ◻️ 🟠 🔘 🔵 ⚪ 🔴 🕐 🕑 🕒 🕓 🕔 🕕 🕖 🕗 🕘 🕙 🕚 🕛 🕜 🕝 🕞 🕟 🕠 🕡 🕢 🕣 🕤 🕥 "
            + "🕦 🕧")),
        Category(name: "Flags", icon: "🚩", emojis: flags)
    ]

    private static var flags: [String] {
        var result = ["🏁", "🚩", "🎌", "🏴", "🏳️", "🏳️‍🌈", "🏳️‍⚧️", "🏴‍☠️"]
        for code in "AD AE AF AG AI AL AM AO AQ AR AS AT AU AW AX AZ BA BB BD BE BF BG BH BI BJ BL BM BN BO BQ BR BS BT BV BW BY BZ CA CC CD CF CG CH CI CK CL CM CN CO CR CU CV CW CX CY CZ DE DJ DK DM DO DZ EC EE EG EH ER ES ET FI FJ FK FM FO FR GA GB GD GE GF GG GH GI GL GM GN GP GQ GR GS GT GU GW GY HK HM HN HR HT HU ID IE IL IM IN IO IQ IR IS IT JE JM JO JP KE KG KH KI KM KN KP KR KW KY KZ LA LB LC LI LK LR LS LT LU LV LY MA MC MD ME MF MG MH MK ML MM MN MO MP MQ MR MS MT MU MV MW MX MY MZ NA NC NE NF NG NI NL NO NP NR NU NZ OM PA PE PF PG PH PK PL PM PN PR PS PT PW PY QA RE RO RS RU RW SA SB SC SD SE SG SH SI SJ SK SL SM SN SO SR SS ST SV SX SY SZ TC TD TF TG TH TJ TK TL TM TN TO TR TT TV TW TZ UA UG UM US UY UZ VA VC VE VG VI VN VU WF WS YE YT ZA ZM ZW".split(separator: " ") {
            var flag = ""
            for letter in code.unicodeScalars {
                if let scalar = UnicodeScalar(0x1F1E6 + letter.value - 65) {
                    flag.unicodeScalars.append(scalar)
                }
            }
            result.append(flag)
        }
        return result
    }
}
