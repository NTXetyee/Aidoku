//
//  LibraryCategorySelectionHeader.swift
//  Aidoku
//
//  Created by Skitty on 2/25/26.
//

import UIKit

// based on MangaListSelectionHeaderDelegate

protocol LibraryCategorySelectionHeaderDelegate: AnyObject {
    func optionSelected(_ indexPath: IndexPath)
}

class LibraryCategorySelectionHeader: UICollectionReusableView {
    weak var delegate: LibraryCategorySelectionHeaderDelegate?

    struct Section {
        var title: String?
        var options: [String] = []
    }
    var options: [Section] = [] {
        didSet { updateMenu() }
    }
    var lockedOptions: [IndexPath] = [] {
        didSet { updateMenu() }
    }

    /// Categories shown as their own pills next to "All" when they exist; every other
    /// category stays in the "More" menu at the end of the strip.
    static let pinnedCategories = ["Reading", "Plan to Read", "Completed"]

    private let titleLabel = UILabel()
    private let menuButton = UIButton(type: .roundedRect)
    private let scrollView = UIScrollView()
    /// Liquid glass capsule (blur material before iOS 26) holding the pills.
    private let glassView = UIVisualEffectView()
    private var centeredConstraint: NSLayoutConstraint?
    private var leadingConstraint: NSLayoutConstraint?
    private let stackView = UIStackView()
    private var pillButtons: [UIButton] = []

    private var selectedSection: Int = 0
    private var selectedOption: Int = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
        constrain()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure() {
        titleLabel.textColor = .secondaryLabel
        addSubview(titleLabel)

        menuButton.showsMenuAsPrimaryAction = true

        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.backgroundColor = .clear
        glassView.layer.cornerRadius = 18
        glassView.layer.cornerCurve = .continuous
        glassView.clipsToBounds = true
        glassView.contentView.addSubview(scrollView)
        addSubview(glassView)

        stackView.axis = .horizontal
        stackView.spacing = 2
        stackView.alignment = .fill
        stackView.addArrangedSubview(menuButton)
        scrollView.addSubview(stackView)

        updateMenu()
    }

    func constrain() {
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        glassView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        stackView.translatesAutoresizingMaskIntoConstraints = false

        // the strip sits centered like the tab bar; the plain "All" menu stays leading
        centeredConstraint = glassView.centerXAnchor.constraint(equalTo: safeAreaLayoutGuide.centerXAnchor)
        leadingConstraint = glassView.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 16)
        leadingConstraint?.isActive = true

        let fitWidth = glassView.widthAnchor.constraint(equalTo: stackView.widthAnchor, constant: stripInset * 2)
        fitWidth.priority = .defaultHigh

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 16),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -4),

            glassView.leadingAnchor.constraint(greaterThanOrEqualTo: safeAreaLayoutGuide.leadingAnchor, constant: 16),
            glassView.trailingAnchor.constraint(lessThanOrEqualTo: safeAreaLayoutGuide.trailingAnchor, constant: -16),
            glassView.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -4),
            glassView.heightAnchor.constraint(equalToConstant: 36),
            fitWidth,

            scrollView.leadingAnchor.constraint(equalTo: glassView.contentView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: glassView.contentView.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: glassView.contentView.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: glassView.contentView.bottomAnchor),

            stackView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: stripInset),
            stackView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -stripInset),
            stackView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: stripInset),
            stackView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -stripInset),
            stackView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor, constant: -stripInset * 2)
        ])
    }

    private var stripInset: CGFloat { 3 }

    private static func glassEffect() -> UIVisualEffect {
        if #available(iOS 26.0, *) {
            let effect = UIGlassEffect()
            effect.isInteractive = true
            return effect
        }
        return UIBlurEffect(style: .systemThinMaterial)
    }

    /// "All" plus the pinned categories that exist, in display order.
    private var pinnedIndexPaths: [IndexPath] {
        guard options[safe: 0]?.options.isEmpty == false else { return [] }
        var result = [IndexPath(row: 0, section: 0)]
        for title in Self.pinnedCategories {
            for (section, item) in options.enumerated() where section > 0 {
                if let row = item.options.firstIndex(of: title) {
                    result.append(IndexPath(row: row, section: section))
                    break
                }
            }
        }
        return result
    }

    private func makePill(title: String, selected: Bool, locked: Bool, action: UIAction?) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.title = title
        config.cornerStyle = .capsule
        config.contentInsets = .init(top: 4, leading: 14, bottom: 4, trailing: 14)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .systemFont(ofSize: 15, weight: selected ? .semibold : .regular)
            return attributes
        }
        config.baseForegroundColor = selected ? .tintColor : .label
        config.background.backgroundColor = selected ? .systemFill : .clear
        if locked {
            config.image = UIImage(systemName: "lock.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11))
            config.imagePadding = 4
        }
        let button = UIButton(configuration: config, primaryAction: action)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }

    private func updateStrip() {
        for button in pillButtons {
            stackView.removeArrangedSubview(button)
            button.removeFromSuperview()
        }
        pillButtons = []

        let pinned = pinnedIndexPaths
        let usesStrip = pinned.count > 1
        let selected = IndexPath(row: selectedOption, section: selectedSection)
        let selectedTitle = options[safe: selectedSection]?.options[safe: selectedOption] ?? ""

        glassView.effect = usesStrip ? Self.glassEffect() : nil
        if usesStrip {
            leadingConstraint?.isActive = false
            centeredConstraint?.isActive = true
        } else {
            centeredConstraint?.isActive = false
            leadingConstraint?.isActive = true
        }

        if usesStrip {
            for (index, indexPath) in pinned.enumerated() {
                guard let title = options[safe: indexPath.section]?.options[safe: indexPath.row] else { continue }
                let button = makePill(
                    title: title,
                    selected: indexPath == selected,
                    locked: lockedOptions.contains(indexPath),
                    action: UIAction { [weak self] _ in self?.setSelectedOption(indexPath) }
                )
                stackView.insertArrangedSubview(button, at: index)
                pillButtons.append(button)
            }
            // the menu becomes the last pill: "More", or the selected category when it isn't pinned
            let customSelected = !pinned.contains(selected)
            var config = makePill(
                title: customSelected ? selectedTitle : "More",
                selected: customSelected,
                locked: customSelected && lockedOptions.contains(selected),
                action: nil
            ).configuration ?? .plain()
            config.image = UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11))
            config.imagePlacement = .trailing
            config.imagePadding = 4
            menuButton.configuration = config
            menuButton.tintColor = customSelected ? .tintColor : .label
        } else {
            // no pinned categories: keep the original "All ⌄" dropdown
            var config = UIButton.Configuration.plain()
            config.title = selectedTitle
            config.image = UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13))
            config.imagePadding = 3
            config.imagePlacement = .trailing
            config.contentInsets = .zero
            config.baseForegroundColor = .label
            menuButton.configuration = config
            menuButton.tintColor = .label
        }
    }

    func updateMenu() {
        var menus: [UIMenuElement] = []
        for (i, section) in options.enumerated() {
            var children: [UIAction] = []
            for (j, option) in section.options.enumerated() {
                let indexPath = IndexPath(row: j, section: i)
                let selected = selectedSection == i && selectedOption == j
                children.append(
                    UIAction(
                        title: option,
                        image: lockedOptions.contains(indexPath) ? UIImage(systemName: "lock.fill") : nil,
                        state: selected ? .on : .off
                    ) { _ in
                        self.setSelectedOption(indexPath)
                    }
                )
            }
            menus.append(UIMenu(title: section.title ?? "", options: .displayInline, children: children))
        }
        let menu = UIMenu(children: menus)
        menuButton.menu = menu

        updateStrip()
    }

    func setSelectedOption(_ indexPath: IndexPath) {
        guard selectedSection != indexPath.section || selectedOption != indexPath.row else {
            return
        }
        selectedSection = indexPath.section
        selectedOption = indexPath.row
        updateMenu()
        delegate?.optionSelected(indexPath)
    }
}
