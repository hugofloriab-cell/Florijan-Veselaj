//
//  TemperatureListView.swift
//  HACCPPocket
//
//  Liste des enceintes : dernier relevé, statut du jour, accès à l'historique.
//

import SwiftUI
import SwiftData

struct TemperatureListView: View {

    @Environment(\.modelContext) private var modelContext
    @Environment(SubscriptionManager.self) private var subscription

    @Query(sort: \Equipment.sortIndex) private var equipments: [Equipment]
    @Query private var probes: [TemperatureProbe]

    @State private var entryTarget: PendingReading?
    @State private var editedEquipment: Equipment?
    @State private var isCreatingEquipment = false
    @State private var showsArchived = false
    @State private var showsPaywall = false

    /// Le lien avec les sondes sans fil.
    ///
    /// Porté par cet écran et non par l'application entière : la collecte
    /// s'arrête quand on quitte l'onglet, ce qui est le comportement voulu
    /// tant que le mode d'arrière-plan n'est pas activé dans le projet. Le
    /// jour où il le sera, cet objet remontera au niveau de l'app.
    @State private var probeBluetooth = ProbeBluetooth()

    private var visibleEquipments: [Equipment] {
        equipments.filter { showsArchived || $0.isActive }
    }

    /// La sonde qui surveille cette enceinte, s'il y en a une.
    private func probe(for equipment: Equipment) -> TemperatureProbe? {
        probes.first { $0.equipment?.persistentModelID == equipment.persistentModelID }
    }

    var body: some View {
        NavigationStack {
            List {
                Section { ProtocolLink(procedure: .temperatureReading) }

                ProbePanel(bluetooth: probeBluetooth)

                ForEach(visibleEquipments) { equipment in
                    VStack(alignment: .leading, spacing: 8) {
                        NavigationLink {
                            EquipmentDetailView(equipment: equipment)
                        } label: {
                            row(for: equipment)
                        }
                        momentButtons(for: equipment)
                    }
                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                        Button {
                            guard subscription.canWrite else { showsPaywall = true; return }
                            entryTarget = PendingReading(
                                equipment: equipment,
                                moment: .suggested()
                            )
                        } label: {
                            Label("Relever", systemImage: "thermometer.medium")
                        }
                        .tint(.brand)
                    }
                    .swipeActions(edge: .trailing) {
                        Button {
                            editedEquipment = equipment
                        } label: {
                            Label("Modifier", systemImage: "pencil")
                        }
                        .tint(.gray)

                        Button {
                            toggleArchive(equipment)
                        } label: {
                            Label(
                                equipment.isActive ? "Archiver" : "Réactiver",
                                systemImage: equipment.isActive ? "archivebox" : "arrow.uturn.backward"
                            )
                        }
                        .tint(equipment.isActive ? .orange : .green)
                    }
                }

                .onMove(perform: moveEquipments)

                if equipments.contains(where: { !$0.isActive }) {
                    Section {
                        Toggle("Afficher les équipements archivés", isOn: $showsArchived)
                    }
                }
            }
            .navigationTitle("Températures")
            .task {
                // Une seule fois : `.task` ne repart qu'au retour sur l'écran,
                // et `start()` comme les abonnements sont idempotents.
                let recorder = ProbeRecorder(context: modelContext)

                probeBluetooth.onStatus  = { recorder.updateStatus($0) }
                probeBluetooth.onHistory = { recorder.recordHistory($0, $1) }

                probeBluetooth.start()
                probeBluetooth.startCollecting()

                // Les deux relevés du jour, écrits même si personne n'a
                // ouvert l'application avant midi.
                recorder.writeDailySummaries()
                recorder.purgeOldSamples()

                await NotificationService.shared.requestAuthorizationIfNeeded()
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        if subscription.canWrite {
                            isCreatingEquipment = true
                        } else {
                            showsPaywall = true
                        }
                    } label: {
                        Label("Ajouter une enceinte", systemImage: "plus")
                    }
                }

                ToolbarItem(placement: .topBarLeading) {
                    EditButton()
                }
            }
            .overlay {
                if visibleEquipments.isEmpty {
                    ContentUnavailableView {
                        Label("Aucune enceinte", systemImage: "refrigerator")
                    } description: {
                        Text("Ajoutez vos frigos, congélateurs et chambres froides pour suivre leurs températures.")
                    } actions: {
                        Button("Ajouter une enceinte") { isCreatingEquipment = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            .sheet(isPresented: $showsPaywall) {
                PaywallView()
            }
            .sheet(item: $entryTarget) { target in
                GuidedTemperatureInputView(
                    equipment: target.equipment,
                    moment: target.moment,
                    context: modelContext
                )
            }
            .sheet(item: $editedEquipment) { equipment in
                EquipmentEditorView(equipment: equipment)
            }
            .sheet(isPresented: $isCreatingEquipment) {
                EquipmentEditorView(equipment: nil, sortIndex: equipments.count)
            }
        }
    }

    // MARK: - Ligne

    private func row(for equipment: Equipment) -> some View {
        HStack(spacing: 12) {
            RowIcon(
                systemImage: equipment.type.systemImage,
                tint: equipment.isActive ? .brand : .secondary
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(equipment.name)
                    .font(.subheadline.weight(.semibold))
                Text("\(equipment.type.label) · \(equipment.formattedRange)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            // Avec une sonde, c'est SA valeur qui s'affiche, pas le dernier
            // relevé du registre.
            //
            // Les deux sont justes et veulent dire deux choses différentes —
            // le registre garde l'écart de 14 h, la sonde dit qu'il est
            // 3 °C maintenant. Mais deux lignes portant le même nom et deux
            // chiffres éloignés, personne ne devine laquelle croire.
            if let probe = probe(for: equipment), !probe.isSilent {
                VStack(alignment: .trailing, spacing: 2) {
                    TemperatureLabel(
                        value: probe.lastValue,
                        isCompliant: equipment.isWithinRange(probe.lastValue)
                    )
                    Label("sonde", systemImage: "dot.radiowaves.forward")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            } else if let reading = equipment.latestReading {
                VStack(alignment: .trailing, spacing: 2) {
                    TemperatureLabel(value: reading.value, isCompliant: reading.isCompliant)
                    Text(AppFormatters.relativeDay(reading.recordedAt))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 6)
    }

    /// Les pastilles Matin et Soir lancent directement la saisie du relevé
    /// correspondant : c'est le geste le plus fréquent de la journée.
    private func momentButtons(for equipment: Equipment) -> some View {
        HStack(spacing: 8) {
            ForEach(ReadingMoment.dailyRoutine, id: \.self) { moment in
                let done = equipment.hasReading(on: .now, moment: moment)

                Button {
                    guard subscription.canWrite else { showsPaywall = true; return }
                    entryTarget = PendingReading(equipment: equipment, moment: moment)
                } label: {
                    StatusBadge(
                        text: moment.label,
                        color: done ? .green : .brand,
                        systemImage: done ? "checkmark" : moment.systemImage
                    )
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(
                    done
                        ? "\(moment.label) déjà relevé pour \(equipment.name), modifier"
                        : "Relever \(moment.label) pour \(equipment.name)"
                )
            }

            if !equipment.isActive {
                StatusBadge(text: "Archivé", color: .orange, systemImage: "archivebox")
            }

            Spacer()
        }
        .padding(.bottom, 4)
    }

    // MARK: - Actions

    /// Réordonne la liste et réécrit les `sortIndex` : l'ordre choisi ici est
    /// celui de la tournée de relevés, il doit coller au parcours réel en cuisine.
    private func moveEquipments(from offsets: IndexSet, to destination: Int) {
        var reordered = visibleEquipments
        reordered.move(fromOffsets: offsets, toOffset: destination)

        for (index, equipment) in reordered.enumerated() {
            equipment.sortIndex = index
        }
        try? modelContext.save()
    }

    /// Un équipement n'est jamais supprimé : son historique doit rester
    /// consultable lors d'un contrôle. On l'archive.
    private func toggleArchive(_ equipment: Equipment) {
        equipment.isActive.toggle()
        try? modelContext.save()
    }
}

#Preview {
    TemperatureListView()
        .modelContainer(AppSchema.preview)
        .environment(UserPreferences.shared)
        .environment(SubscriptionManager.shared)
}
