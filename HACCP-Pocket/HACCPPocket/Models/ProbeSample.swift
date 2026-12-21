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

    /// Humidité relative en pour-cent, `nil` quand la sonde n'en mesure pas.
    ///
    /// Optionnelle et non « zéro par défaut » : une sonde sans hygromètre et
    /// une étuve à 0 % ne se ressemblent pas, et tracer la seconde à la
    /// place de la première inventerait une mesure.
    var humidity: Double?

    var qualityRawValue: Int = 0

    /// Vrai pour toute mesure venue de l'historique de la sonde — c'est-à-dire
    /// toutes, aujourd'hui.
    ///
    /// Le champ reste : une saisie manuelle ou une sonde filaire branchée en
    /// direct donneraient des mesures qui ne sont pas des rattrapages, et la
    /// distinction compte pour juger de la fiabilité de l'horodatage.
    var isBackfilled: Bool = false

    var probe: TemperatureProbe?

    init(
        measuredAt: Date,
        value: Double,
        humidity: Double? = nil,
        quality: SampleQuality,
        isBackfilled: Bool,
        probe: TemperatureProbe?
    ) {
        self.measuredAt = measuredAt
        self.value = value
        self.humidity = humidity
        self.qualityRawValue = quality.rawValue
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
