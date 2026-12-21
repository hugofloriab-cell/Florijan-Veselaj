//
//  EquipmentEditorView.swift
//  HACCPPocket
//
//  Création et modification d'une enceinte. Choisir un type pré-remplit la
//  plage réglementaire recommandée, que l'utilisateur reste libre d'ajuster.
//

import SwiftUI
import SwiftData

struct EquipmentEditorView: View {

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    private let equipment: Equipment?
    private let sortIndex: Int

    @State private var name: String
    @State private var type: EquipmentType
    @State private var location: String
    @State private var minText: String
    @State private var maxText: String
    @State private var isActive: Bool

    /// `equipment` à `nil` crée une nouvelle enceinte.
    init(equipment: Equipment?, sortIndex: Int = 0) {
        self.equipment = equipment
        self.sortIndex = equipment?.sortIndex ?? sortIndex

        let type = equipment?.type ?? .positiveCold
        let range = equipment?.acceptedRange ?? type.recommendedRange

        _name = State(initialValue: equipment?.name ?? "")
        _type = State(initialValue: type)
        _location = State(initialValue: equipment?.location ?? "")
        _minText = State(initialValue: EquipmentEditorView.format(range.lowerBound))
        _maxText = State(initialValue: EquipmentEditorView.format(range.upperBound))
        _isActive = State(initialValue: equipment?.isActive ?? true)

        // Une enceinte déjà créée garde ses seuils ; une nouvelle prend ceux
        // de son type. Les enceintes froides n'en ont aucun, et c'est voulu.
        let humidity = equipment?.acceptedHumidityRange ?? type.recommendedHumidity
        _monitorsHumidity = State(initialValue: humidity != nil)
        _minHumidityText = State(
            initialValue: humidity.map { EquipmentEditorView.format($0.lowerBound) } ?? ""
        )
        _maxHumidityText = State(
            initialValue: humidity.map { EquipmentEditorView.format($0.upperBound) } ?? ""
        )
    }

    @State private var monitorsHumidity: Bool
    @State private var minHumidityText: String
    @State private var maxHumidityText: String

    private var minHumidity: Double? { AppFormatters.parseTemperature(minHumidityText) }
    private var maxHumidity: Double? { AppFormatters.parseTemperature(maxHumidityText) }

    private var minValue: Double? { AppFormatters.parseTemperature(minText) }
    private var maxValue: Double? { AppFormatters.parseTemperature(maxText) }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && minValue != nil
            && maxValue != nil
    }

    private var isRangeInverted: Bool {
        guard let minValue, let maxValue else { return false }
        return minValue > maxValue
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Identification") {
                    TextField("Nom (ex. Frigo cuisine)", text: $name)

                    Picker("Type", selection: $type) {
                        ForEach(EquipmentType.allCases) { type in
                            Label(type.label, systemImage: type.systemImage).tag(type)
                        }
                    }
                    .onChange(of: type) { _, newValue in
                        applyRecommendedRange(for: newValue)
                    }

                    TextField("Emplacement (facultatif)", text: $location)
                }

                standardsSection

                Section {
                    HStack {
                        Text("Minimum")
                        Spacer()
                        TextField("0,0", text: $minText)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numbersAndPunctuation)
                            .frame(maxWidth: 100)
                        Text("°C").foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Maximum")
                        Spacer()
                        TextField("4,0", text: $maxText)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numbersAndPunctuation)
                            .frame(maxWidth: 100)
                        Text("°C").foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Plage acceptée")
                } footer: {
                    if isRangeInverted {
                        Label("Le minimum est supérieur au maximum : les valeurs seront inversées à l'enregistrement.",
                              systemImage: "info.circle")
                    } else {
                        Text("Valeur recommandée pour ce type : \(AppFormatters.range(type.recommendedRange)).")
                    }
                }

                humiditySection

                if equipment != nil {
                    Section {
                        Toggle("Enceinte en service", isOn: $isActive)
                    } footer: {
                        Text("Une enceinte archivée disparaît des relevés quotidiens, mais son historique reste consultable.")
                    }
                }
            }
            .navigationTitle(equipment == nil ? "Nouvelle enceinte" : "Modifier l'enceinte")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Enregistrer") { save() }
                        .disabled(!canSave)
                }
            }
        }
    }

    // MARK: - Normes réglementaires

    /// Les normes applicables à ce type d'enceinte.
    private var availableStandards: [ColdChainStandard] {
        ColdChainStandard.allCases.filter { $0.applicableTypes.contains(type) }
    }

    /// La norme dont la plage correspond exactement à celle saisie.
    private var selectedStandard: ColdChainStandard? {
        guard let minValue, let maxValue else { return nil }
        let lower = Swift.min(minValue, maxValue)
        let upper = Swift.max(minValue, maxValue)
        return availableStandards.first {
            $0.range.lowerBound == lower && $0.range.upperBound == upper
        }
    }

    /// Choisir ce que l'enceinte contient plutôt que saisir deux nombres :
    /// un cuisinier sait ce qu'il range dans son frigo, il n'a pas à savoir
    /// que la viande hachée se conserve à +2 °C.
    @ViewBuilder
    private var standardsSection: some View {
        if !availableStandards.isEmpty {
            Section {
                ForEach(availableStandards) { standard in
                    Button {
                        apply(standard)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: standard.systemImage)
                                .foregroundStyle(.brand)
                                .frame(width: 24)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(standard.label)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                Text(AppFormatters.range(standard.range))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }

                            Spacer(minLength: 8)

                            RegulatoryBadge(note: standard.note)

                            if selectedStandard == standard {
                                Image(systemName: "checkmark")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.brand)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            } header: {
                Text("Que contient cette enceinte ?")
            } footer: {
                Text("Appuyez sur une denrée pour appliquer sa température réglementaire. Vous pouvez toujours ajuster la plage à la main juste en dessous — et une consigne du fabricant plus stricte l'emporte toujours.")
            }
        }
    }

    private func apply(_ standard: ColdChainStandard) {
        minText = EquipmentEditorView.format(standard.range.lowerBound)
        maxText = EquipmentEditorView.format(standard.range.upperBound)
    }

    // MARK: - Actions

    /// Le changement de type ne réécrit la plage que si l'utilisateur n'a pas
    /// déjà personnalisé la sienne.
    private func applyRecommendedRange(for newType: EquipmentType) {
        guard equipment == nil else { return }
        minText = EquipmentEditorView.format(newType.recommendedRange.lowerBound)
        maxText = EquipmentEditorView.format(newType.recommendedRange.upperBound)

        // Sans cette ligne, passer une enceinte en « Étuve de pousse »
        // changeait sa plage de température et laissait l'humidité à zéro :
        // la surveillance n'aurait jamais démarré, sans rien dire.
        let humidity = newType.recommendedHumidity
        monitorsHumidity = humidity != nil
        minHumidityText = humidity.map { EquipmentEditorView.format($0.lowerBound) } ?? ""
        maxHumidityText = humidity.map { EquipmentEditorView.format($0.upperBound) } ?? ""
    }

    /// L'hygrométrie, quand elle a un sens.
    ///
    /// Proposée d'après le type — 75 à 85 % pour une étuve de pousse, 40 à
    /// 65 % pour une réserve sèche, rien pour le froid — mais jamais imposée.
    /// Une chambre froide équipée d'un hygromètre peut vouloir la suivre, et
    /// une étuve pilotée à la main peut ne pas vouloir d'alerte.
    ///
    /// Les relevés d'humidité ne vont pas au registre réglementaire : aucun
    /// texte ne l'exige, c'est un paramètre de fabrication. Le pied de
    /// section le dit, pour que personne ne croie à un oubli.
    private var humiditySection: some View {
        Section {
            Toggle("Surveiller l'humidité", isOn: $monitorsHumidity.animation())

            if monitorsHumidity {
                HStack {
                    Text("Minimum")
                    Spacer()
                    TextField("75", text: $minHumidityText)
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.numbersAndPunctuation)
                        .frame(maxWidth: 100)
                    Text("% HR").foregroundStyle(.secondary)
                }
                HStack {
                    Text("Maximum")
                    Spacer()
                    TextField("85", text: $maxHumidityText)
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.numbersAndPunctuation)
                        .frame(maxWidth: 100)
                    Text("% HR").foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Humidité")
        } footer: {
            if monitorsHumidity {
                Text("Ne s'applique qu'aux sondes équipées d'un hygromètre : les autres "
                     + "ignorent ces seuils. Les relevés d'humidité alimentent la courbe "
                     + "et les alertes, pas le registre de températures — aucun texte ne "
                     + "l'impose, c'est un paramètre de fabrication.")
            } else if let recommended = type.recommendedHumidity {
                Text("Valeur recommandée pour ce type : "
                     + String(format: "%.0f à %.0f %%.",
                              recommended.lowerBound, recommended.upperBound))
            } else {
                Text("Inutile en enceinte froide : l'air y est à plus de 90 % en "
                     + "permanence, et alerter là-dessus ne produirait que du bruit.")
            }
        }
    }

    private func save() {
        guard let minValue, let maxValue else { return }

        let lower = Swift.min(minValue, maxValue)
        let upper = Swift.max(minValue, maxValue)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)

        if let equipment {
            equipment.name = trimmedName
            equipment.type = type
            equipment.location = location
            equipment.minTemperature = lower
            equipment.maxTemperature = upper
            equipment.minHumidity = humidityBounds?.lowerBound ?? 0
            equipment.maxHumidity = humidityBounds?.upperBound ?? 0
            equipment.isActive = isActive
        } else {
            let created = Equipment(
                name: trimmedName,
                type: type,
                location: location,
                minTemperature: lower,
                maxTemperature: upper,
                sortIndex: sortIndex
            )
            created.minHumidity = humidityBounds?.lowerBound ?? 0
            created.maxHumidity = humidityBounds?.upperBound ?? 0
            modelContext.insert(created)
        }

        try? modelContext.save()
        dismiss()
    }

    /// Les bornes d'humidité retenues, ou `nil` si la surveillance est
    /// coupée ou la saisie incomplète. Bornées à 0–100 : au-delà, la
    /// grandeur n'existe pas.
    private var humidityBounds: (lowerBound: Double, upperBound: Double)? {
        guard monitorsHumidity, let minHumidity, let maxHumidity else { return nil }
        let lower = Swift.max(0, Swift.min(minHumidity, maxHumidity))
        let upper = Swift.min(100, Swift.max(minHumidity, maxHumidity))
        guard upper > lower else { return nil }
        return (lower, upper)
    }

    private static func format(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1)).locale(AppFormatters.locale))
    }
}

#Preview {
    EquipmentEditorView(equipment: nil)
        .modelContainer(AppSchema.preview)
}
