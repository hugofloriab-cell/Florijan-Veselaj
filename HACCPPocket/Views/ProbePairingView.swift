//
//  ProbePairingView.swift
//  HACCPPocket
//
//  Associer une sonde, et voir ce qu'elle raconte.
//
//  Le déroulé tient en trois gestes : on passe l'aimant sur la sonde, on la
//  choisit dans la liste, on dit à quelle enceinte elle appartient. Les
//  seuils suivent l'enceinte, l'historique arrive tout seul.
//
//  Le réseau Wi-Fi ne se règle pas ici : la sonde le lit dans son `config.h`
//  au moment de la compilation. L'y envoyer par radio n'aurait aucun effet.
//

import Charts
import SwiftData
import SwiftUI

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
                Text(message).font(.caption).foregroundStyle(.secondary)
            }

            if let serial = bluetooth.syncingSerial, let status = bluetooth.syncStatus {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("\(serial) — \(status)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

        } header: {
            Text("Sondes sans fil")
        } footer: {
            Text("Une sonde relève la température toute seule, même la nuit et porte fermée. "
                 + "Ses relevés sont récupérés dès qu'un téléphone passe à portée. "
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
                Text(probe.label).font(.subheadline.weight(.medium))

                if let warning = probe.warning {
                    Text(warning).font(.caption).foregroundStyle(.red)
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
    @State private var intervalMinutes = 30
    @State private var isPairing = false

    var body: some View {
        NavigationStack {
            Form {
                instructionsSection
                discoverySection
                if selected != nil { destinationSection }
                if let status = bluetooth.syncStatus, isPairing {
                    Section { Text(status).font(.callout) }
                }
            }
            .navigationTitle("Nouvelle sonde")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") {
                        bluetooth.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Associer", action: pair)
                        .disabled(selected == nil || chosenEquipment == nil || isPairing)
                }
            }
            .task { bluetooth.startPairingScan() }
            .onDisappear { bluetooth.stopPairingScan() }
        }
    }

    private var instructionsSection: some View {
        Section {
            Label("Passez l'aimant sur la sonde", systemImage: "1.circle.fill")
            Label("Choisissez-la dans la liste", systemImage: "2.circle.fill")
            Label("Dites à quelle enceinte elle appartient", systemImage: "3.circle.fill")
        } footer: {
            Text("L'aimant n'est pas obligatoire : la sonde s'annonce d'elle-même "
                 + "régulièrement. Il évite simplement d'attendre son prochain réveil.")
        }
    }

    @ViewBuilder
    private var discoverySection: some View {
        Section("Sondes détectées") {
            if let message = bluetooth.availability.message {
                // Dire pourquoi la liste est vide vaut mieux que la laisser
                // tourner indéfiniment : sans ça, on ne sait pas distinguer
                // « rien à portée » de « la radio est éteinte ».
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if bluetooth.discovered.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(bluetooth.isPairingScan ? "Recherche…" : "Démarrage de la radio…")
                        .foregroundStyle(.secondary)
                }
            }

            if !bluetooth.advertisesWithoutService.isEmpty {
                Text("Cette sonde ne publie pas son identifiant de service dans son "
                     + "annonce. Elle fonctionnera application ouverte, mais pas en "
                     + "arrière-plan : iOS n'autorise alors qu'un scan filtré.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            ForEach(bluetooth.discovered) { probe in
                Button {
                    selected = probe
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(probe.name)
                            Text(probe.isManualWake
                                 ? "Réveillée à l'instant"
                                 : probe.signalLabel)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let celsius = probe.celsius {
                            Text(AppFormatters.temperature(celsius))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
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
                ForEach([5, 10, 15, 30, 60], id: \.self) { minutes in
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

    private func pair() {
        guard let probe = selected, let destination = chosenEquipment else { return }
        isPairing = true

        let record = TemperatureProbe(
            serial: probe.name,
            advertisedName: probe.name,
            equipment: destination
        )
        record.peripheralUUID = probe.id.uuidString
        record.intervalMinutes = intervalMinutes
        modelContext.insert(record)
        // Enregistré tout de suite : l'historique peut arriver dans la
        // seconde, et il lui faut une sonde connue où se ranger.
        try? modelContext.save()

        // Les seuils suivent l'enceinte, pas la sonde : la même sonde posée
        // dans une banque à +4 ou dans un congélateur à −20 prend les limites
        // de son poste, sans réglage à faire.
        bluetooth.pair(probe, settings: ProbeSettings(
            intervalMinutes: intervalMinutes,
            calibrationOffset: nil,
            range: destination.type.supportsThresholdAlerts ? destination.acceptedRange : nil,
            locationName: destination.name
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

            cadenceSection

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

    /// La cadence de mesure, et de quoi synchroniser tout de suite.
    ///
    /// Ce réglage était imposé au moment de l'appairage, sans possibilité
    /// d'y revenir — une sonde réglée à trente minutes ne donnait alors plus
    /// signe de vie pendant une demi-heure, et rien dans l'écran ne disait
    /// pourquoi.
    ///
    /// La cadence décide de l'autonomie bien plus que tout le reste : une
    /// mesure par minute consomme trente fois une mesure par demi-heure.
    /// Trente minutes suffisent à une chambre froide, dont l'inertie se
    /// compte en dizaines de minutes ; la minute ne sert qu'à l'établi.
    private var cadenceSection: some View {
        Section {
            Picker("Une mesure toutes les", selection: $probe.intervalMinutes) {
                ForEach([1, 5, 10, 15, 30, 60], id: \.self) { minutes in
                    Text("\(minutes) min").tag(minutes)
                }
            }
            .onChange(of: probe.intervalMinutes) { _, minutes in
                // Posé en attente : la sonde dort, le réglage partira à sa
                // prochaine fenêtre radio — ou tout de suite si on synchronise.
                bluetooth.push(
                    ProbeSettings(intervalMinutes: minutes),
                    toSerialNamed: probe.advertisedName
                )
            }

            Button {
                bluetooth.syncNow(
                    serial: probe.advertisedName,
                    settings: ProbeSettings(
                        intervalMinutes: probe.intervalMinutes,
                        calibrationOffset: probe.calibrationOffset,
                        range: probe.monitoredRange,
                        locationName: probe.equipment?.name
                    )
                )
            } label: {
                Label("Synchroniser maintenant", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(bluetooth.syncingSerial != nil)

            if let status = bluetooth.syncStatus,
               bluetooth.syncingSerial == probe.advertisedName || bluetooth.syncingSerial == nil {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }

        } header: {
            Text("Cadence")
        } footer: {
            Text("Le changement part à la prochaine fenêtre radio de la sonde. "
                 + "Pour l'appliquer tout de suite, passez l'aimant puis touchez "
                 + "« Synchroniser maintenant » dans les secondes qui suivent — "
                 + "entre deux fenêtres, la sonde dort et ne répond pas.")
        }
    }

    /// La vérification contre un thermomètre étalonné.
    ///
    /// Ce n'est pas un confort : une sonde non vérifiée rend tout le registre
    /// contestable. Et le DS18B20 n'est donné à ±0,5 °C qu'entre −10 et
    /// +85 °C — dans un congélateur à −20 °C, l'écart peut atteindre 2 °C.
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
            Text("Plongez la sonde et un thermomètre étalonné dans un bain d'eau glacée, "
                 + "attendez la stabilisation, puis saisissez la valeur de référence. "
                 + "La correction part à la sonde à sa prochaine fenêtre radio. "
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

        // La sonde dort : le réglage part à sa prochaine fenêtre radio.
        bluetooth.push(
            ProbeSettings(calibrationOffset: probe.calibrationOffset),
            toSerialNamed: probe.advertisedName
        )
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
                    description: Text("Les relevés arriveront à la prochaine fenêtre radio.")
                )
            }
        }
    }
}
