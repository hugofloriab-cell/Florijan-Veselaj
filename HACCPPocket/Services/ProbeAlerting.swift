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

    // MARK: - Chercher un épisode

    /// Le plus long passage continu hors plage d'une suite de mesures.
    ///
    /// Écrit une fois pour les deux grandeurs : la température et
    /// l'humidité se jugent exactement pareil — un écart ne compte que
    /// s'il dure, et un retour dans la plage remet le compteur à zéro.
    /// Seuls les seuils et ce qu'on en fait diffèrent.
    private static func longestExcursion(
        _ points: [(date: Date, value: Double)],
        _ range: ClosedRange<Double>
    ) -> (start: Date, end: Date, worst: Double)? {

        var runStart: Date?
        var worst: Double = 0
        var longest: (start: Date, end: Date, worst: Double)?

        for point in points {
            if range.contains(point.value) {
                if let start = runStart { keepLonger(&longest, (start, point.date, worst)) }
                runStart = nil
                worst = 0
            } else {
                if runStart == nil { runStart = point.date; worst = point.value }
                else if isWorse(point.value, than: worst, range: range) { worst = point.value }
            }
        }
        if let start = runStart, let last = points.last {
            keepLonger(&longest, (start, last.date, worst))
        }
        return longest
    }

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

        // L'épisode est une chose, l'instant présent en est une autre : il
        // faut les deux. Sans le second, une alerte levée ce matin continue
        // d'annoncer « hors plage depuis N minutes » tout l'après-midi.
        let stillOut = samples.last.map { !range.contains($0.value) } ?? false

        guard let episode = Self.longestExcursion(
                  samples.map { (date: $0.measuredAt, value: $0.value) },
                  range
              ),
              episode.end.timeIntervalSince(episode.start) / 60
                  >= Double(probe.alertDelayMinutes)
        else {
            // Aucun écart assez long dans la fenêtre : on solde, sauf si une
            // alerte attend encore d'être vue par quelqu'un.
            if !stillOut, !probe.hasUnacknowledgedAlert {
                probe.excursionStartedAt = nil
                probe.excursionEndedAt = nil
                probe.excursionWorstValue = 0
                probe.alertRaisedAt = nil
                probe.alertAcknowledgedAt = nil
            }
            return
        }

        // L'épisode retenu, à jour — y compris sa fin, qui peut tomber
        // alors qu'il avait déjà été signalé.
        probe.excursionStartedAt = episode.start
        probe.excursionWorstValue = episode.worst
        probe.excursionEndedAt = stillOut ? nil : episode.end

        // Déjà signalé : on a mis la fin à jour, on ne prévient pas deux fois.
        if let raised = probe.alertRaisedAt, raised >= episode.start { return }

        probe.alertRaisedAt = episode.end
        probe.alertAcknowledgedAt = nil

        let minutes = Int(episode.end.timeIntervalSince(episode.start) / 60)
        let worstLabel = AppFormatters.temperature(episode.worst)
        let quand = episode.start.formatted(date: .omitted, time: .shortened)

        guard Date.now.timeIntervalSince(episode.end) < Self.staleAfter else { return }

        Self.notify(
            identifier: "haccp.probe.alert.\(probe.serial)",
            title: "\(probe.label) : écart de température",
            body: "\(worstLabel) pendant \(minutes) min à partir de \(quand)."
                + (stillOut ? " Toujours hors plage." : " Revenu dans la plage."),
            isCritical: true
        )
    }

    // MARK: - L'humidité

    /// Même traitement que la température, et pourtant pas la même chose.
    ///
    /// Une étuve peut tenir ses 28 °C en ayant perdu sa vapeur : l'écart
    /// d'humidité se suit donc à part, avec ses propres dates, sinon le
    /// second disparaîtrait derrière le premier.
    ///
    /// Et il ne produit **aucune entrée au registre**. Ce n'est pas un
    /// oubli : l'hygrométrie n'est imposée par aucun texte, c'est un
    /// paramètre de fabrication. L'alerte prévient le boulanger que sa
    /// pousse est en train d'être ratée — elle n'a rien à faire dans une
    /// pièce réglementaire.
    func reviewHumidity(probe: TemperatureProbe) {
        guard let range = probe.monitoredHumidityRange else { return }

        let since = Date.now.addingTimeInterval(-24 * 3600)
        let points = probe.samples
            .filter { $0.measuredAt >= since }
            .sorted { $0.measuredAt < $1.measuredAt }
            .compactMap { sample -> (date: Date, value: Double)? in
                guard let humidity = sample.humidity else { return nil }
                return (sample.measuredAt, humidity)
            }
        guard !points.isEmpty else { return }

        let backInRange = points.last.map { range.contains($0.value) } ?? false

        guard let episode = Self.longestExcursion(points, range),
              episode.end.timeIntervalSince(episode.start) / 60
                  >= Double(probe.alertDelayMinutes)
        else {
            if backInRange, !probe.hasUnacknowledgedHumidityAlert {
                probe.humidityExcursionStartedAt = nil
                probe.humidityAlertRaisedAt = nil
                probe.humidityAlertAcknowledgedAt = nil
            }
            return
        }

        if let raised = probe.humidityAlertRaisedAt, raised >= episode.start { return }

        probe.humidityExcursionStartedAt = episode.start
        probe.humidityAlertRaisedAt = episode.end
        probe.humidityAlertAcknowledgedAt = nil

        guard Date.now.timeIntervalSince(episode.end) < Self.staleAfter else { return }

        let minutes = Int(episode.end.timeIntervalSince(episode.start) / 60)
        Self.notify(
            identifier: "haccp.probe.humidity.\(probe.serial)",
            title: "\(probe.label) : humidité hors plage",
            body: String(format: "%.0f %% HR pendant %d min. Plage attendue : %.0f à %.0f %%.",
                         episode.worst, minutes, range.lowerBound, range.upperBound),
            isCritical: true
        )
    }

    func acknowledgeHumidity(_ probe: TemperatureProbe) {
        probe.humidityAlertAcknowledgedAt = .now
        probe.humidityAlertRaisedAt = nil
        probe.humidityExcursionStartedAt = nil
        UNUserNotificationCenter.current().removeDeliveredNotifications(
            withIdentifiers: ["haccp.probe.humidity.\(probe.serial)"]
        )
    }

    // MARK: - Prise en compte

    /// L'opérateur a vu l'alerte. La bannière disparaît, l'écart reste.
    func acknowledge(_ probe: TemperatureProbe) {
        probe.alertAcknowledgedAt = .now
        probe.alertRaisedAt = nil
        probe.excursionStartedAt = nil
        probe.excursionEndedAt = nil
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
