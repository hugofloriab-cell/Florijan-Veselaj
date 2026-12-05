//
//  ProbePairingView.swift
//  HACCPPocket
//
//  Associer une sonde, comme on associe une imprimante.
//
//  Le déroulé tient en trois gestes : on appuie sur le bouton de la sonde,
//  on la choisit dans la liste, on dit à quelle enceinte elle appartient.
//  Le reste — réseau, période, historique — est rempli d'avance ou récupéré
//  tout seul.
//

import Charts
import CoreBluetooth
import Security
import SwiftData
import SwiftUI

// MARK: - Le mot de passe du Wi-Fi

/// Gardé dans le trousseau, jamais dans les réglages.
///
/// Le mot de passe du Wi-Fi du restaurant est saisi une fois et resservira à
/// toutes les sondes suivantes. Dans `UserDefaults` il partirait en clair
/// dans chaque sauvegarde de l'iPhone ; ici, non.
enum WiFiKeychain {

    private static let account = "haccp.wifi.password"

    static var password: String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty
        else { return nil }
        return value
    }

    static func store(_ value: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(base as CFDictionary)

        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return }

        var item = base
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }
}

// MARK: - Le panneau dans l'écran Températures

struct ProbePanel: View {

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \TemperatureProbe.label) private var probes: [TemperatureProbe]

    @State private var showsPairing = false

    let bluetooth: ProbeBluetooth

    private var alerting: [TemperatureProbe] {
        probes.filter(\.hasUnacknowledgedAlert)
    }

    var body: some View {
        if !alerting.isEmpty {
            Section {
                ForEach(alerting) { probe in
                    ProbeAlertBanner(probe: probe)
                }
            }
        }

        Section {
            ForEach(probes) { probe in
                NavigationLink {
                    ProbeDetailView(probe: probe, bluetooth: bluetooth)
                } label: {
                    ProbeRow(probe: probe)
                }
            }
            .onDelete(perform: delete)

            Button {
                showsPairing = true
            } label: {
                Label("Associer une sonde", systemImage: "sensor.tag.radiowaves.forward")
            }
            .disabled(bluetooth.availability != .ready)

            if let message = bluetooth.availability.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        } header: {
            Text("Sondes sans fil")
        } footer: {
            Text("Une sonde relève la température toute seule, même la nuit et porte fermée. "
                 + "Le registre ne retient que les relevés du matin, du soir et les écarts — "
                 + "c'est toujours vous qui les validez.")
        }
        .sheet(isPresented: $showsPairing) {
            ProbePairingView(bluetooth: bluetooth)
        }
    }

    private func delete(_ offsets: IndexSet) {
        for index in offsets { modelContext.delete(probes[index]) }
    }
}

/// Une alerte confirmée, et le bouton qui l'endosse.
///
/// Elle ne disparaît pas toute seule, même si la température est revenue :
/// quelqu'un doit l'avoir vue. Un écart qui s'efface sans que personne ne
/// l'ait lu ne vaut pas mieux que pas de surveillance du tout.
private struct ProbeAlertBanner: View {

    @Environment(\.modelContext) private var modelContext
    let probe: TemperatureProbe

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(probe.label) hors plage")
                        .font(.subheadline.weight(.semibold))
                    if let started = probe.excursionStartedAt {
                        Text("\(AppFormatters.temperature(probe.excursionWorstValue)) "
                             + "depuis \(started.formatted(date: .omitted, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }

            if let equipment = probe.equipment {
                Text("Plage attendue : \(equipment.formattedRange)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button("J'ai vu") {
                ProbeAlerting(context: modelContext).acknowledge(probe)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }
}

private struct ProbeRow: View {

    let probe: TemperatureProbe

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: probe.isSilent
                  ? "sensor.tag.radiowaves.forward.slash"
                  : "sensor.tag.radiowaves.forward")
                .foregroundStyle(probe.isSilent ? AnyShapeStyle(.red) : AnyShapeStyle(.tint))
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(probe.label)
                    .font(.subheadline.weight(.medium))

                if let warning = probe.warning {
                    Text(warning)
                        .font(.caption)
                        .foregroundStyle(.red)
                } else {
                    Text(probe.equipment?.name ?? "Non affectée")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if !probe.isSilent {
                Text(AppFormatters.temperature(probe.lastValue))
                    .font(.headline)
                    .monospacedDigit()
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - La feuille d'appairage

struct ProbePairingView: View {

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(filter: #Predicate<Equipment> { $0.isActive },
           sort: \Equipment.sortIndex) private var equipment: [Equipment]

    let bluetooth: ProbeBluetooth

    @State private var selected: DiscoveredProbe?
    @State private var chosenEquipment: Equipment?
    @State private var ssid = ""
    @State private var password = ""
    @State private var intervalMinutes = 5
    @State private var isPairing = false

    var body: some View {
        NavigationStack {
            Form {
                instructionsSection
                discoverySection
                if selected != nil {
                    destinationSection
                    networkSection
                }
                if let status = bluetooth.pairingStatus {
                    Section { Text(status).font(.callout) }
                }
            }
            .navigationTitle("Nouvelle sonde")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") {
                        bluetooth.cancelPairing()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Associer", action: pair)
                        .disabled(selected == nil || chosenEquipment == nil || isPairing)
                }
            }
            .task {
                bluetooth.startPairingScan()
                password = WiFiKeychain.password ?? ""
                // Évite de faire taper un nom de réseau debout devant une
                // chambre froide. Le mot de passe, lui, iOS ne le donne pas.
                if let current = await ProbeBluetooth.currentSSID() { ssid = current }
            }
            .onDisappear { bluetooth.stopPairingScan() }
        }
    }

    private var instructionsSection: some View {
        Section {
            Label("Appuyez sur le bouton de la sonde", systemImage: "1.circle.fill")
            Label("Choisissez-la dans la liste", systemImage: "2.circle.fill")
            Label("Dites à quelle enceinte elle appartient", systemImage: "3.circle.fill")
        } footer: {
            Text("La sonde ne se laisse configurer que pendant deux minutes après l'appui "
                 + "sur son bouton. C'est ce qui empêche quelqu'un de l'extérieur de la régler.")
        }
    }

    @ViewBuilder
    private var discoverySection: some View {
        Section("Sondes détectées") {
            if bluetooth.discovered.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Recherche…").foregroundStyle(.secondary)
                }
            }

            ForEach(bluetooth.discovered) { probe in
                Button {
                    selected = probe
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(probe.name)
                            Text(probe.signalLabel)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if selected?.id == probe.id {
                            Image(systemName: "checkmark").foregroundStyle(.tint)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var destinationSection: some View {
        // Un en-tête en `Text` et non `Section("Enceinte")` : la forme avec
        // titre en chaîne n'accepte pas de pied de section.
        Section {
            Picker("Enceinte surveillée", selection: $chosenEquipment) {
                Text("Choisir…").tag(Equipment?.none)
                ForEach(equipment) { item in
                    Text(item.name).tag(Equipment?.some(item))
                }
            }

            Picker("Une mesure toutes les", selection: $intervalMinutes) {
                ForEach([1, 5, 10, 15, 30, 60], id: \.self) { minutes in
                    Text("\(minutes) min").tag(minutes)
                }
            }

            if let chosenEquipment {
                LabeledContent("Plage surveillée") {
                    Text(chosenEquipment.type.supportsThresholdAlerts
                         ? chosenEquipment.formattedRange
                         : "Pas de surveillance")
                        .foregroundStyle(.secondary)
                }

                if chosenEquipment.type.supportsThresholdAlerts {
                    LabeledContent("Alerte après") {
                        Text("\(chosenEquipment.type.alertDelayMinutes) min d'écart continu")
                            .foregroundStyle(.secondary)
                    }
                }
            }

        } header: {
            Text("Enceinte")
        } footer: {
            if let chosenEquipment, chosenEquipment.type.supportsThresholdAlerts {
                Text("La plage vient de l'enceinte : modifiez-la dans sa fiche et la sonde "
                     + "suivra. L'alerte n'arrive qu'après un écart continu, pour ne pas "
                     + "sonner à chaque dégivrage ou chaque porte ouverte.")
            } else if chosenEquipment != nil {
                Text("Une cellule de refroidissement est hors plage pendant tout son cycle : "
                     + "la surveillance par seuils y est désactivée.")
            }
        }
    }

    private var networkSection: some View {
        Section {
            TextField("Nom du réseau", text: $ssid)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            SecureField("Mot de passe du Wi-Fi", text: $password)

        } header: {
            Text("Wi-Fi du restaurant")
        } footer: {
            Text("Facultatif. Avec le Wi-Fi, la sonde remonte ses mesures même quand personne "
                 + "n'est à côté. Sans lui, elles sont récupérées en Bluetooth dès qu'un "
                 + "téléphone passe à portée — rien n'est perdu, c'est juste plus tardif.")
        }
    }

    private func pair() {
        guard let probe = selected, let destination = chosenEquipment else { return }
        isPairing = true
        WiFiKeychain.store(password)

        let record = TemperatureProbe(
            serial: probe.name,
            advertisedName: probe.name,
            equipment: destination
        )
        record.peripheralUUID = probe.id.uuidString
        record.intervalMinutes = intervalMinutes
        record.isWiFiConfigured = !ssid.isEmpty
        modelContext.insert(record)

        // Les seuils suivent l'enceinte, pas la sonde. La même sonde posée
        // dans une banque à +4 ou dans un congélateur à −20 prend les
        // limites de son poste, sans réglage à faire.
        bluetooth.pair(probe, settings: ProbeSettings(
            ssid: ssid,
            password: password,
            serverURL: "",
            intervalMinutes: intervalMinutes,
            calibrationOffset: 0,
            range: destination.type.supportsThresholdAlerts ? destination.acceptedRange : nil,
            alertDelayMinutes: destination.type.alertDelayMinutes
        ))
    }
}

// MARK: - Détail d'une sonde

struct ProbeDetailView: View {

    @Bindable var probe: TemperatureProbe
    let bluetooth: ProbeBluetooth

    @State private var referenceValue = ""

    var body: some View {
        List {
            Section {
                ProbeChart(probe: probe)
                    .frame(height: 220)
                    .listRowInsets(EdgeInsets())
                    .padding(.vertical, 8)
            }

            Section("Identité") {
                TextField("Nom", text: $probe.label)
                LabeledContent("Diffusé sous") {
                    Text(probe.advertisedName).foregroundStyle(.secondary)
                }
                LabeledContent("Enceinte") {
                    Text(probe.equipment?.name ?? "—").foregroundStyle(.secondary)
                }
                LabeledContent("Plage surveillée") {
                    Text(probe.monitoredRange == nil
                         ? "Pas de surveillance"
                         : (probe.equipment?.formattedRange ?? "—"))
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Alerte après") {
                    Text(probe.monitoredRange == nil
                         ? "—"
                         : "\(probe.alertDelayMinutes) min d'écart continu")
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Batterie") {
                    Text(probe.batteryPercent < 0 ? "—" : "\(probe.batteryPercent) %")
                        .foregroundStyle(probe.isBatteryLow ? .red : .secondary)
                }
            }

            verificationSection
        }
        .navigationTitle(probe.label)
        .navigationBarTitleDisplayMode(.inline)
    }

    /// La vérification contre un thermomètre étalonné.
    ///
    /// Ce n'est pas un confort : une sonde non vérifiée rend tout le registre
    /// contestable. Et le DS18B20 n'est donné à ±0,5 °C qu'entre −10 et
    /// +85 °C — dans un congélateur à −20 °C, l'écart peut atteindre 2 °C.
    /// Le décalage saisi ici est appliqué dans la sonde elle-même.
    private var verificationSection: some View {
        Section {
            LabeledContent("Dernière vérification") {
                Text(probe.verifiedAt?.formatted(date: .abbreviated, time: .omitted) ?? "Jamais")
                    .foregroundStyle(probe.needsVerification ? .red : .secondary)
            }

            LabeledContent("Correction appliquée") {
                Text(AppFormatters.temperature(probe.calibrationOffset))
                    .foregroundStyle(.secondary)
            }

            HStack {
                TextField("Valeur du thermomètre de référence", text: $referenceValue)
                    .keyboardType(.numbersAndPunctuation)
                Button("Régler", action: calibrate)
                    .disabled(reference == nil)
            }

        } header: {
            Text("Vérification")
        } footer: {
            Text("Placez un thermomètre étalonné à côté de la sonde, attendez la stabilisation, "
                 + "puis saisissez sa valeur. L'écart est corrigé dans la sonde. "
                 + "À refaire au moins une fois par an.")
        }
    }

    private var reference: Double? {
        Double(referenceValue.replacingOccurrences(of: ",", with: "."))
    }

    private func calibrate() {
        guard let reference else { return }
        probe.calibrationOffset += reference - probe.lastValue
        probe.verifiedAt = .now
        referenceValue = ""
        // Le nouveau décalage part à la sonde au prochain appairage : elle
        // n'est joignable que pendant sa fenêtre de configuration.
    }
}

// MARK: - La courbe

struct ProbeChart: View {

    let probe: TemperatureProbe

    private var samples: [ProbeSample] {
        let since = Date.now.addingTimeInterval(-24 * 3600)
        return probe.samples
            .filter { $0.isUsable && $0.measuredAt >= since }
            .sorted { $0.measuredAt < $1.measuredAt }
    }

    var body: some View {
        Chart {
            if let range = probe.equipment?.acceptedRange {
                RectangleMark(
                    yStart: .value("Min", range.lowerBound),
                    yEnd: .value("Max", range.upperBound)
                )
                .foregroundStyle(.green.opacity(0.10))
            }

            ForEach(samples) { sample in
                LineMark(
                    x: .value("Heure", sample.measuredAt),
                    y: .value("Température", sample.value)
                )
                .interpolationMethod(.monotone)
                .foregroundStyle(.tint)

                // Les mesures douteuses sont montrées, pas cachées : un
                // registre dont on efface ce qui dérange ne prouve rien.
                if sample.quality == .suspect {
                    PointMark(
                        x: .value("Heure", sample.measuredAt),
                        y: .value("Température", sample.value)
                    )
                    .foregroundStyle(.orange)
                    .symbolSize(40)
                }
            }
        }
        .chartXAxis { AxisMarks(values: .stride(by: .hour, count: 6)) }
        .chartYAxis { AxisMarks(position: .leading) }
        .overlay {
            if samples.isEmpty {
                ContentUnavailableView(
                    "Aucune mesure",
                    systemImage: "chart.xyaxis.line",
                    description: Text("Les mesures apparaîtront dès que la sonde sera à portée.")
                )
            }
        }
    }
}
