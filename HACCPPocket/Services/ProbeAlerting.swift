//
//  ProbeAlerting.swift
//  HACCPPocket
//
//  Décider quand une température devient une alerte.
//
//  ─────────────────────────────────────────────────────────────────────────
//  LE PROBLÈME N'EST PAS DE DÉTECTER, C'EST DE SE TAIRE
//  ─────────────────────────────────────────────────────────────────────────
//
//  Comparer une mesure à deux seuils est trivial. Ce qui est difficile, et
//  ce qui décide si la fonction sera utilisée ou coupée au bout d'une
//  semaine, c'est de ne pas sonner pour rien.
//
//  Une enceinte sort de sa plage plusieurs fois par jour sans que rien
//  n'aille mal : dégivrage automatique, livraison, porte ouverte le temps de
//  sortir un bac, coup de feu. Une alerte à chaque fois, c'est cinq ou six
//  notifications quotidiennes dont aucune n'appelle d'action — et un
//  cuisinier qui désactive tout. La surveillance devient alors pire
//  qu'absente : elle ne préviendra pas le jour où le compresseur lâchera.
//
//  D'où la règle : on n'alerte que sur un écart CONTINU plus long que ce que
//  dure un incident normal pour ce type d'enceinte. Trente minutes pour une
//  chambre froide, quarante-cinq pour un congélateur dont les cycles de
//  dégivrage sont plus longs, quinze pour un maintien au chaud où la zone de
//  danger ne pardonne pas.
//
//  Un retour dans la plage remet le compteur à zéro : un aller-retour ne
//  confirme rien.
//
//  ─────────────────────────────────────────────────────────────────────────
//  CE QUI EST ÉCRIT AU REGISTRE N'OBÉIT PAS À LA MÊME RÈGLE
//  ─────────────────────────────────────────────────────────────────────────
//
//  La temporisation sert à décider quand DÉRANGER quelqu'un. Elle ne décide
//  pas de ce qui est conservé : toute mesure hors plage entre au registre,
//  dès la première, même si elle ne déclenche aucune notification. Filtrer
//  le registre serait falsifier une pièce réglementaire.
//

import Foundation
import SwiftData
import UserNotifications

@MainActor
struct ProbeAlerting {

    let context: ModelContext

    /// Au-delà, on considère que l'écart appartient au passé et qu'il est
    /// trop tard pour déranger : il reste au registre, sans notification.
    private static let staleAfter: TimeInterval = 12 * 3600

    // MARK: - Rattrapage

    /// Relit l'historique d'une sonde après une récupération de mesures.
    ///
    /// Une sonde sans Wi-Fi peut rendre une nuit entière d'un coup, le matin,
    /// quand le téléphone repasse à portée. L'écart de trois heures du
    /// vendredi soir est alors tout aussi réel — il doit apparaître, même si
    /// l'app ne l'a pas vu arriver.
    func reviewBackfill(probe: TemperatureProbe) {
        guard let range = probe.monitoredRange else { return }

        let since = Date.now.addingTimeInterval(-24 * 3600)
        let samples = probe.samples
            .filter { $0.isUsable && $0.measuredAt >= since }
            .sorted { $0.measuredAt < $1.measuredAt }
        guard !samples.isEmpty else { return }

        var runStart: Date?
        var worst: Double = 0
        var longest: (start: Date, end: Date, worst: Double)?

        for sample in samples {
            if range.contains(sample.value) {
                if let start = runStart {
                    Self.keepLonger(&longest, (start, sample.measuredAt, worst))
                }
                runStart = nil
                worst = 0
            } else {
                if runStart == nil { runStart = sample.measuredAt; worst = sample.value }
                else if Self.isWorse(sample.value, than: worst, range: range) { worst = sample.value }
            }
        }
        if let start = runStart, let last = samples.last {
            Self.keepLonger(&longest, (start, last.measuredAt, worst))
        }

        // Rien d'anormal, et la dernière mesure est dans la plage : l'écart
        // en cours, s'il y en avait un, est terminé.
        let backInRange = samples.last.map { range.contains($0.value) } ?? false

        guard let episode = longest,
              episode.end.timeIntervalSince(episode.start) / 60
                  >= Double(probe.alertDelayMinutes)
        else {
            if backInRange, !probe.hasUnacknowledgedAlert {
                probe.excursionStartedAt = nil
                probe.excursionWorstValue = 0
                probe.alertRaisedAt = nil
                probe.alertAcknowledgedAt = nil
            }
            return
        }

        let minutes = episode.end.timeIntervalSince(episode.start) / 60

        // Déjà signalé : ne pas réveiller deux fois pour le même épisode.
        if let raised = probe.alertRaisedAt, raised >= episode.start { return }

        probe.excursionStartedAt = episode.start
        probe.excursionWorstValue = episode.worst
        probe.alertRaisedAt = episode.end
        probe.alertAcknowledgedAt = nil

        let worstLabel = AppFormatters.temperature(episode.worst)
        let quand = episode.start.formatted(date: .omitted, time: .shortened)

        Self.notify(
            identifier: "haccp.probe.backfill.\(probe.serial)",
            title: "\(probe.label) : écart détecté",
            body: "\(worstLabel) pendant \(Int(minutes)) min à partir de \(quand). "
                + "Relevé récupéré après coup — à vérifier au registre.",
            isCritical: true
        )
    }

    // MARK: - Prise en compte

    /// L'opérateur a vu l'alerte. La bannière disparaît, l'écart reste.
    func acknowledge(_ probe: TemperatureProbe) {
        probe.alertAcknowledgedAt = .now
        probe.alertRaisedAt = nil
        probe.excursionStartedAt = nil
        probe.excursionWorstValue = 0
        UNUserNotificationCenter.current().removeDeliveredNotifications(
            withIdentifiers: ["haccp.probe.alert.\(probe.serial)",
                              "haccp.probe.backfill.\(probe.serial)"]
        )
    }

    // MARK: - Outils

    private static func isWorse(
        _ value: Double,
        than reference: Double,
        range: ClosedRange<Double>
    ) -> Bool {
        deviation(value, range) > deviation(reference, range)
    }

    private static func deviation(_ value: Double, _ range: ClosedRange<Double>) -> Double {
        if value < range.lowerBound { return range.lowerBound - value }
        if value > range.upperBound { return value - range.upperBound }
        return 0
    }

    private static func keepLonger(
        _ best: inout (start: Date, end: Date, worst: Double)?,
        _ candidate: (start: Date, end: Date, worst: Double)
    ) {
        let duration = candidate.end.timeIntervalSince(candidate.start)
        if let current = best, current.end.timeIntervalSince(current.start) >= duration { return }
        best = candidate
    }

    /// Une notification locale, remplacée si une plus récente arrive pour la
    /// même sonde : deux alertes empilées pour la même enceinte n'aident pas.
    private static func notify(
        identifier: String,
        title: String,
        body: String,
        isCritical: Bool
    ) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        // Volontairement le son ordinaire : `defaultCritical` réclame
        // l'autorisation « alertes critiques » d'Apple, accordée au
        // compte-gouttes et à des usages médicaux. C'est le niveau
        // d'interruption, plus bas, qui fait passer l'alerte devant un
        // mode de concentration.
        content.sound = .default
        content.interruptionLevel = isCritical ? .timeSensitive : .active
        content.threadIdentifier = "haccp.probes"

        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        )
    }
}
