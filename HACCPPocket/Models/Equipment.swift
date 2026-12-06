//
//  Equipment.swift
//  HACCPPocket
//
//  Équipement soumis à un contrôle de température (enceinte froide, vitrine,
//  maintien au chaud...). C'est le pivot du relevé quotidien.
//

import Foundation
import SwiftData

// MARK: - Type d'équipement

enum EquipmentType: String, Codable, CaseIterable, Identifiable, Sendable {
    case positiveCold   // Armoire / frigo positif
    case negativeCold   // Congélateur
    case coldRoom       // Chambre froide
    case displayCase    // Vitrine réfrigérée
    case blastChiller   // Cellule de refroidissement rapide
    case hotHolding     // Maintien au chaud (bain-marie, étuve)
    case proofingChamber // Étuve de pousse (boulangerie)
    case dryStorage      // Réserve sèche

    var id: String { rawValue }

    var label: String {
        switch self {
        case .positiveCold:  "Enceinte positive"
        case .negativeCold:  "Congélateur"
        case .coldRoom:      "Chambre froide"
        case .displayCase:   "Vitrine réfrigérée"
        case .blastChiller:  "Cellule de refroidissement"
        case .hotHolding:    "Maintien au chaud"
        case .proofingChamber: "Étuve de pousse"
        case .dryStorage:      "Réserve sèche"
        }
    }

    var systemImage: String {
        switch self {
        case .positiveCold:  "refrigerator"
        case .negativeCold:  "snowflake"
        case .coldRoom:      "door.left.hand.closed"
        case .displayCase:   "rectangle.split.3x1"
        case .blastChiller:  "wind.snow"
        case .hotHolding:    "flame"
        case .proofingChamber: "cloud.sun"
        case .dryStorage:      "shippingbox"
        }
    }

    /// Plage de température recommandée (°C), proposée par défaut à la création.
    /// L'utilisateur reste libre de l'ajuster selon ses propres procédures.
    var recommendedRange: ClosedRange<Double> {
        switch self {
        case .positiveCold:  0...4
        case .negativeCold:  (-24)...(-18)
        case .coldRoom:      0...4
        case .displayCase:   0...4
        case .blastChiller:  (-20)...10
        case .hotHolding:    63...90
        case .proofingChamber: 25...30
        case .dryStorage:      10...20
        }
    }

    /// Plage d'humidité relative recommandée, en pour-cent. `nil` quand
    /// l'hygrométrie n'a pas de sens pour ce type d'enceinte.
    ///
    /// Les valeurs viennent des usages du métier, pas d'un texte : aucune
    /// réglementation n'impose d'humidité. Une pousse se mène autour de
    /// 80 % — en dessous la pâte croûte, au-dessus elle colle — et une
    /// réserve sèche se tient sous 65 %, seuil au-delà duquel les farines
    /// moisissent et les cartons s'affaissent.
    ///
    /// Rien pour le froid : l'air y est à plus de 90 % en permanence, et le
    /// mesurer n'apprendrait rien sur les denrées.
    var recommendedHumidity: ClosedRange<Double>? {
        switch self {
        case .proofingChamber: 75...85
        case .dryStorage:      40...65
        default:               nil
        }
    }


    /// Minutes d'écart continu avant qu'une sonde confirme une alerte.
    ///
    /// ─────────────────────────────────────────────────────────────────────
    /// C'EST LE RÉGLAGE QUI DÉCIDE SI LA SURVEILLANCE SERA UTILISÉE OU COUPÉE
    /// ─────────────────────────────────────────────────────────────────────
    ///
    /// Une enceinte sort de sa plage plusieurs fois par jour sans que rien
    /// n'aille mal : dégivrage, livraison, coup de feu, porte restée ouverte
    /// le temps de sortir un bac. Alerter à la première mesure hors plage,
    /// c'est une poignée de fausses alertes quotidiennes — et un cuisinier
    /// qui coupe les notifications avant la fin de la semaine. La
    /// surveillance est alors pire qu'absente : elle ne préviendra pas le
    /// jour où le compresseur lâchera pour de bon.
    ///
    /// Les délais ci-dessous sont calés sur la durée des incidents normaux :
    /// un dégivrage de congélateur tient vingt à trente minutes, jamais
    /// quarante-cinq.
    ///
    /// Le maintien au chaud fait exception dans l'autre sens : sous 63 °C,
    /// la multiplication microbienne reprend en quelques dizaines de
    /// minutes, et il n'y a pas de dégivrage à tolérer.
    var alertDelayMinutes: Int {
        switch self {
        case .positiveCold:  30
        case .coldRoom:      30
        case .displayCase:   30
        case .negativeCold:  45   // les cycles de dégivrage sont plus longs
        case .hotHolding:    15   // la zone de danger ne pardonne pas
        case .blastChiller:  0    // hors plage par construction : pas d'alerte
        case .proofingChamber: 10 // une pousse dure une heure : rien à laisser passer
        case .dryStorage:    120  // une réserve dérive lentement, et les
                                  // portes y restent ouvertes
        }
    }

    /// Faux pour la cellule de refroidissement : elle passe volontairement de
    /// +63 à +10 °C, donc hors plage pendant tout son cycle. Y poser une
    /// alerte produirait un signal permanent et sans aucun sens.
    var supportsThresholdAlerts: Bool {
        self != .blastChiller
    }

    /// Nombre de relevés attendus par jour pour ce type d'équipement.
    var expectedReadingsPerDay: Int {
        switch self {
        case .blastChiller: 0   // Relevé ponctuel, uniquement lors d'un usage
        default:            2   // Matin + soir
        }
    }
}

// MARK: - Modèle

@Model
final class Equipment {

    var name: String = ""

    /// Le type est persisté sous forme de `String` : sur iOS 17, `#Predicate`
    /// ne sait pas comparer un enum stocké. On garde la valeur brute filtrable
    /// et on expose l'enum via une propriété calculée.
    var typeRawValue: String = ""

    /// Emplacement physique (cuisine, réserve, laboratoire...).
    var location: String = ""

    var minTemperature: Double = 0
    var maxTemperature: Double = 0

    /// Seuils d'humidité relative, en pour-cent. Inactifs tant que les deux
    /// valent zéro — c'est le cas de toutes les enceintes froides.
    var minHumidity: Double = 0
    var maxHumidity: Double = 0

    /// Ordre d'affichage dans la liste des relevés.
    var sortIndex: Int = 0

    /// Archivage doux : on ne supprime jamais un équipement qui possède un
    /// historique, la réglementation impose de conserver les enregistrements.
    var isActive: Bool = true

    var createdAt: Date = Date.now

    @Relationship(deleteRule: .cascade, inverse: \TemperatureReading.equipment)
    var readings: [TemperatureReading] = []

    init(
        name: String,
        type: EquipmentType,
        location: String = "",
        minTemperature: Double? = nil,
        maxTemperature: Double? = nil,
        sortIndex: Int = 0,
        isActive: Bool = true,
        createdAt: Date = .now
    ) {
        self.name = name
        self.typeRawValue = type.rawValue
        self.location = location
        self.minTemperature = minTemperature ?? type.recommendedRange.lowerBound
        self.maxTemperature = maxTemperature ?? type.recommendedRange.upperBound
        self.minHumidity = type.recommendedHumidity?.lowerBound ?? 0
        self.maxHumidity = type.recommendedHumidity?.upperBound ?? 0
        self.sortIndex = sortIndex
        self.isActive = isActive
        self.createdAt = createdAt
    }
}

// MARK: - Logique métier

extension Equipment {

    var type: EquipmentType {
        get { EquipmentType(rawValue: typeRawValue) ?? .positiveCold }
        set { typeRawValue = newValue.rawValue }
    }

    /// Plage acceptée, toujours ordonnée même si l'utilisateur saisit min > max.
    var acceptedRange: ClosedRange<Double> {
        let lower = Swift.min(minTemperature, maxTemperature)
        let upper = Swift.max(minTemperature, maxTemperature)
        return lower...upper
    }

    /// La plage d'humidité surveillée, ou `nil` si elle ne l'est pas.
    var acceptedHumidityRange: ClosedRange<Double>? {
        let lower = Swift.min(minHumidity, maxHumidity)
        let upper = Swift.max(minHumidity, maxHumidity)
        guard upper > lower else { return nil }
        return lower...upper
    }

    var monitorsHumidity: Bool { acceptedHumidityRange != nil }

    func isWithinRange(_ value: Double) -> Bool {
        acceptedRange.contains(value)
    }

    /// Ex. « 0,0 °C à 4,0 °C »
    var formattedRange: String {
        AppFormatters.range(acceptedRange)
    }

    var latestReading: TemperatureReading? {
        readings.max { $0.recordedAt < $1.recordedAt }
    }

    /// Relevés d'un jour donné, du plus récent au plus ancien.
    func readings(on day: Date, calendar: Calendar = .current) -> [TemperatureReading] {
        readings
            .filter { calendar.isDate($0.recordedAt, inSameDayAs: day) }
            .sorted { $0.recordedAt > $1.recordedAt }
    }

    /// Indique si le relevé attendu à ce moment de la journée a déjà été saisi.
    func hasReading(on day: Date, moment: ReadingMoment, calendar: Calendar = .current) -> Bool {
        readings(on: day, calendar: calendar).contains { $0.moment == moment }
    }

    /// Moments de la journée encore à saisir : c'est ce qui alimente le tableau
    /// de bord « il vous reste 2 relevés à faire aujourd'hui ».
    func pendingMoments(on day: Date, calendar: Calendar = .current) -> [ReadingMoment] {
        guard isActive, type.expectedReadingsPerDay > 0 else { return [] }
        return ReadingMoment.dailyRoutine.filter { !hasReading(on: day, moment: $0, calendar: calendar) }
    }

    /// Nombre de non-conformités sur une période, pour les statistiques mensuelles.
    func nonCompliantCount(since date: Date) -> Int {
        readings.filter { $0.recordedAt >= date && !$0.isCompliant }.count
    }
}
