//
//  ShareViewController.swift
//  ShareExtension
//
//  Zdieľanie z iných aplikácií (Fotky, Súbory, Mail…). Príjemcu si používateľ
//  vyberie priamo tu — appka sa neotvára. iOS totiž rozšíreniu nedovolí
//  otvoriť svoju aplikáciu, a rovnako to robí WhatsApp aj Signal.
//
//  Ak appka ešte nestihla odložiť kontakty (napr. hneď po inštalácii, pred
//  prvým prihlásením), súbory sa uložia a používateľ ich odošle z appky.
//

import UIKit
import SwiftUI
import UniformTypeIdentifiers

/// Položka čakajúca v appke. Rovnaký tvar číta `ShareInbox` na strane appky.
private struct InboxItem: Codable {
    let file: String
    let name: String
}

@objc(ShareViewController)
final class ShareViewController: UIViewController {

    private var files: [SharedFile] = []

    private let card = UIView()
    private let label = UILabel()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let button = UIButton(type: .system)

    override func viewDidLoad() {
        super.viewDidLoad()
        setupUI()
        loadAttachments()
    }

    // MARK: - Načítanie zdieľaného obsahu

    private func loadAttachments() {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }

        guard !providers.isEmpty else {
            show(message: "Tento obsah sa nedá poslať.")
            return
        }

        let group = DispatchGroup()
        let lock = NSLock()
        var loaded: [SharedFile] = []

        for provider in providers {
            // Poradie je dôležité: film a obrázok majú vlastné reprezentácie,
            // `data` je posledná záchrana pre všetko ostatné (PDF, dokumenty).
            let candidates: [UTType] = [.movie, .image, .pdf, .data]
            guard let type = candidates.first(where: {
                provider.hasItemConformingToTypeIdentifier($0.identifier)
            }) else { continue }

            group.enter()
            provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                defer { group.leave() }
                // Systém súbor zmaže hneď po návrate z tohto bloku, takže
                // kópiu musíme spraviť tu a teraz.
                guard let url, let file = Self.store(url) else { return }
                lock.lock()
                loaded.append(file)
                lock.unlock()
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.files = loaded
            guard !loaded.isEmpty else {
                self.show(message: "Súbor sa nepodarilo načítať.")
                return
            }
            self.presentPickerOrFallback()
        }
    }

    /// Prekopíruje súbor do spoločného úložiska.
    private static func store(_ source: URL) -> SharedFile? {
        guard let dir = SharedStore.directory else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let original = source.lastPathComponent
        let destination = dir.appendingPathComponent(UUID().uuidString + "-" + original)
        do {
            try FileManager.default.copyItem(at: source, to: destination)
        } catch {
            return nil
        }
        return SharedFile(url: destination, name: original)
    }

    // MARK: - Výber príjemcu

    private func presentPickerOrFallback() {
        guard let config = SharedStore.loadConfig(),
              !(config.people.isEmpty && config.groups.isEmpty) else {
            // Appka ešte nemá čo ponúknuť — nechaj súbory čakať v nej.
            saveForApp()
            show(message: "Súbory sú uložené. Otvorte BFG Client a vyberte, komu ich poslať.")
            return
        }

        let picker = SharePicker(
            files: files,
            config: config,
            onFinished: { [weak self] in self?.finish(cleanUp: true) },
            onCancel: { [weak self] in self?.finish(cleanUp: true) }
        )

        let host = UIHostingController(rootView: picker)
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        host.didMove(toParent: self)

        card.isHidden = true
    }

    /// Núdzová cesta: zapíš súbory do zoznamu, ktorý appka ponúkne po otvorení.
    private func saveForApp() {
        guard let dir = SharedStore.directory else { return }
        let manifest = dir.appendingPathComponent("inbox.json")

        var all: [InboxItem] = []
        if let data = try? Data(contentsOf: manifest),
           let existing = try? JSONDecoder().decode([InboxItem].self, from: data) {
            all = existing
        }
        all.append(contentsOf: files.map { InboxItem(file: $0.url.lastPathComponent, name: $0.name) })
        if let data = try? JSONEncoder().encode(all) {
            try? data.write(to: manifest, options: .atomic)
        }
    }

    /// Po odoslaní aj po zrušení upraceme súbory, nech sa nekopia v úložisku.
    private func finish(cleanUp: Bool) {
        if cleanUp {
            for file in files { try? FileManager.default.removeItem(at: file.url) }
        }
        extensionContext?.completeRequest(returningItems: nil)
    }

    // MARK: - UI núdzovej hlášky

    private func setupUI() {
        view.backgroundColor = UIColor.black.withAlphaComponent(0.35)

        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 18
        card.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)

        label.text = "Pripravujem…"
        label.textAlignment = .center
        label.numberOfLines = 0
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.textColor = .label

        spinner.startAnimating()

        button.setTitle("Hotovo", for: .normal)
        button.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        button.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        button.isHidden = true

        let stack = UIStackView(arrangedSubviews: [spinner, label, button])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            card.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 32),
            card.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -32),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 320),

            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 28),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -24),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -24)
        ])
    }

    private func show(message: String) {
        spinner.stopAnimating()
        spinner.isHidden = true
        label.text = message
        button.isHidden = false
    }

    @objc private func closeTapped() {
        // Súbory necháme — čakajú v appke.
        finish(cleanUp: false)
    }
}
