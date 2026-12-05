//
//  ProbeSample.swift
//  HACCPPocket
//
//  Une mesure brute venue d'une sonde sans fil.
//
//  Ce n'est pas une pièce du registre : c'est la matière de la courbe. Le
//  registre, lui, ne reçoit que les synthèses et les anomalies — voir le
//  commentaire en tête de `TemperatureProbe`.
//

import Foundation
import SwiftData

/// Ce que vaut une mesure. La sonde le dit elle-même.
enum SampleQuality: Int, Codable, Sendable {
    case ok        = 0
    case suspect   = 1   // variation impossible : le capteur, pas l'enceinte
    case failure   = 2   // capteur muet ou incohérent

    var label: String {
        switch self {
        case .ok:      "Mesure"
        case .suspect: "Douteuse"
        case .failure: "Panne capteur"
        }
    }
}

@Model
final class ProbeSample {

    /// Date calculée par le téléphone à la réception : `maintenant − âge`.
    ///
    /// La sonde ne date rien elle-même. Son oscillateur RTC dérive de
    /// plusieurs pour cent sur une semaine de sommeil ; elle ne transmet
    /// donc que l'âge de chaque mesure, et l'heure juste vient d'ici.
    var measuredAt: Date = Date.now

    var value: Double = 0

    var qualityRawValue: Int = 0

    /// Numéro de séquence de la sonde : l'anti-doublon.
    var sequence: Int = 0

    /// Vrai si la mesure est arrivée par l'historique plutôt qu'en direct.
    /// Sa date est alors reconstituée, donc un peu moins sûre.
    var isBackfilled: Bool = false

    var probe: TemperatureProbe?

    init(
        measuredAt: Date,
        value: Double,
        quality: SampleQuality,
        sequence: Int,
        isBackfilled: Bool,
        probe: TemperatureProbe?
    ) {
        self.measuredAt = measuredAt
        self.value = value
        self.qualityRawValue = quality.rawValue
        self.sequence = sequence
        self.isBackfilled = isBackfilled
        self.probe = probe
    }
}

extension ProbeSample {

    var quality: SampleQuality {
        SampleQuality(rawValue: qualityRawValue) ?? .ok
    }

    /// Une mesure en panne n'a pas de valeur : elle marque un trou daté.
    var isUsable: Bool { quality != .failure }
}
