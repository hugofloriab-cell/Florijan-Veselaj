//
//  ProbeRecorder.swift
//  HACCPPocket
//
//  Ce qui transforme une mesure radio en donnée du registre.
//
//  ─────────────────────────────────────────────────────────────────────────
//  LA SONDE NOURRIT LE REGISTRE, ELLE NE LE REMPLIT PAS
//  ─────────────────────────────────────────────────────────────────────────
//
//  Toutes les mesures vont dans `ProbeSample` : c'est la courbe, et elle se
//  purge au bout de quatre-vingt-dix jours.
//
//  Le registre réglementaire, lui, ne reçoit que trois choses :
//
//    · la synthèse du matin et celle du soir, une par enceinte ;
//    · chaque sortie de plage, dès la première mesure concernée ;
//    · rien d'autre.
//
//  Un inspecteur qui ouvre le registre doit y lire une journée, pas trois
//  cents lignes. Et la synthèse porte la valeur la plus défavorable de la
//  demi-journée, jamais une moyenne : une moyenne lisse précisément ce
//  qu'on cherche à détecter.
//
//  ─────────────────────────────────────────────────────────────────────────
//  CE QUE LA SONDE NE FAIT PAS
//  ─────────────────────────────────────────────────────────────────────────
//
//  Elle ne signe rien. Le règlement 852/2004 veut un responsable identifié
//  derrière chaque contrôle ; un relevé automatique entre donc au registre
//  avec la mention « sonde », et c'est l'opérateur qui l'endosse en validant
//  — ou qui écrit l'action corrective si la valeur est sortie de la plage.
//

import Foundation
import SwiftData

@MainActor
struct ProbeRecorder {

    let context: ModelContext

    /// Durée de conservation des mesures brutes.
    static let sampleRetention: TimeInterval = 90 * 24 * 3600

    // MARK: - Entrée

    /// Range une mesure. Sans effet si elle est déjà connue.
    func record(_ reading: ProbeReadingData) {
        guard let probe = probe(serial: reading.serial) else { return }

        // La sonde rediffuse, et l'historique recoupe le direct : on vérifie
        // par la séquence, qui est le seul identifiant fiable d'une mesure.
        if !reading.isBackfilled, reading.sequence <= probe.lastSequence { return }
        if reading.isBackfilled, hasSample(probe: probe, at: reading.measuredAt) { return }

        let sample = ProbeSample(
            measuredAt: reading.measuredAt,
            value: reading.value,
            quality: reading.quality,
            sequence: reading.sequence,
            isBackfilled: reading.isBackfilled,
            probe: probe
        )
        context.insert(sample)

        if !reading.isBackfilled {
            probe.lastSequence = reading.sequence
            probe.lastSeenAt = reading.measuredAt
            if reading.quality != .failure { probe.lastValue = reading.value }
        }

        if reading.quality != .failure {
            promoteIfOutOfRange(sample, probe: probe)
            if !reading.isBackfilled {
                ProbeAlerting(context: context).evaluate(sample, probe: probe)
            }
        }
    }

    /// Range un historique récupéré d'un coup, puis le relit.
    ///
    /// L'écart ne se juge pas mesure par mesure mais sur une suite : une
    /// sonde sans Wi-Fi peut rendre une nuit entière le matin venu, et
    /// l'épisode de trois heures du vendredi soir doit ressortir même si
    /// l'app ne l'a pas vu arriver.
    func recordHistory(_ readings: [ProbeReadingData]) {
        guard let serial = readings.first?.serial,
              let probe = probe(serial: serial)
        else { return }

        for reading in readings.sorted(by: { $0.measuredAt < $1.measuredAt }) {
            record(reading)
        }
        ProbeAlerting(context: context).reviewBackfill(probe: probe)
    }

    // MARK: - Du brut vers le registre

    /// Une sortie de plage entre au registre tout de suite.
    ///
    /// Pas à la fin de la journée : une chambre froide qui monte à 10 °C à
    /// 14 h doit apparaître à 14 h, avec sa case « action corrective » vide
    /// et visible. C'est ce vide qui fera réagir quelqu'un.
    private func promoteIfOutOfRange(_ sample: ProbeSample, probe: TemperatureProbe) {
        guard let equipment = probe.equipment else { return }
        let range = equipment.acceptedRange
        guard !range.contains(sample.value) else { return }

        // Une seule entrée par épisode : tant que l'enceinte reste hors
        // plage, on ne réécrit pas la même anomalie toutes les cinq minutes.
        if let last = lastAutomaticReading(for: equipment),
           !last.isCompliant,
           sample.measuredAt.timeIntervalSince(last.recordedAt) < 3600 {
            return
        }

        let reading = TemperatureReading(
            value: sample.value,
            equipment: equipment,
            moment: .other,
            operatorName: "",
            comment: "Relevé automatique — sonde \(probe.label)",
            recordedAt: sample.measuredAt
        )
        context.insert(reading)
    }

    /// Écrit les deux relevés du jour s'ils manquent encore.
    ///
    /// À appeler au lancement de l'app et au passage au premier plan : la
    /// synthèse du matin doit exister même si personne n'a ouvert l'app
    /// avant midi.
    func writeDailySummaries(now: Date = .now, calendar: Calendar = .current) {
        let probes = (try? context.fetch(FetchDescriptor<TemperatureProbe>())) ?? []

        for probe in probes {
            guard let equipment = probe.equipment else { continue }

            for moment in ReadingMoment.dailyRoutine {
                guard let window = Self.window(for: moment, on: now, calendar: calendar),
                      window.upperBound <= now,                       // demi-journée finie
                      !hasReading(equipment: equipment, moment: moment, on: now, calendar: calendar)
                else { continue }

                let samples = probe.samples.filter {
                    $0.isUsable && window.contains($0.measuredAt)
                }
                guard !samples.isEmpty else { continue }

                // La valeur la plus défavorable, pas la moyenne : on cherche
                // l'écart, et une moyenne le dissout.
                let range = equipment.acceptedRange
                let worst = samples.max { lhs, rhs in
                    Self.deviation(lhs.value, range) < Self.deviation(rhs.value, range)
                }!

                let reading = TemperatureReading(
                    value: worst.value,
                    equipment: equipment,
                    moment: moment,
                    operatorName: "",
                    comment: "Relevé automatique — sonde \(probe.label), "
                           + "valeur la plus défavorable sur \(samples.count) mesures",
                    recordedAt: worst.measuredAt
                )
                context.insert(reading)
            }
        }
    }

    /// Supprime les mesures brutes trop vieilles. Le registre, lui, ne se
    /// purge jamais : il doit tenir cinq ans.
    func purgeOldSamples(now: Date = .now) {
        let limit = now.addingTimeInterval(-Self.sampleRetention)
        let descriptor = FetchDescriptor<ProbeSample>(
            predicate: #Predicate { $0.measuredAt < limit }
        )
        for sample in (try? context.fetch(descriptor)) ?? [] {
            context.delete(sample)
        }
    }

    // MARK: - Outils

    private static func deviation(_ value: Double, _ range: ClosedRange<Double>) -> Double {
        if value < range.lowerBound { return range.lowerBound - value }
        if value > range.upperBound { return value - range.upperBound }
        return 0
    }

    private static func window(
        for moment: ReadingMoment,
        on date: Date,
        calendar: Calendar
    ) -> ClosedRange<Date>? {
        let start = calendar.startOfDay(for: date)
        switch moment {
        case .morning:
            guard let end = calendar.date(byAdding: .hour, value: 12, to: start) else { return nil }
            return start...end
        case .evening:
            guard let begin = calendar.date(byAdding: .hour, value: 12, to: start),
                  let end = calendar.date(byAdding: .hour, value: 23, to: start) else { return nil }
            return begin...end
        default:
            return nil
        }
    }

    private func probe(serial: String) -> TemperatureProbe? {
        let descriptor = FetchDescriptor<TemperatureProbe>(
            predicate: #Predicate { $0.advertisedName == serial || $0.serial == serial }
        )
        return try? context.fetch(descriptor).first
    }

    private func hasSample(probe: TemperatureProbe, at date: Date) -> Bool {
        // Deux mesures à moins d'une minute l'une de l'autre sont la même :
        // l'historique reconstitue des dates à la seconde près, pas mieux.
        probe.samples.contains { abs($0.measuredAt.timeIntervalSince(date)) < 60 }
    }

    private func lastAutomaticReading(for equipment: Equipment) -> TemperatureReading? {
        equipment.readings
            .filter { $0.comment.hasPrefix("Relevé automatique") }
            .max { $0.recordedAt < $1.recordedAt }
    }

    private func hasReading(
        equipment: Equipment,
        moment: ReadingMoment,
        on date: Date,
        calendar: Calendar
    ) -> Bool {
        equipment.readings.contains {
            $0.moment == moment && calendar.isDate($0.recordedAt, inSameDayAs: date)
        }
    }
}
