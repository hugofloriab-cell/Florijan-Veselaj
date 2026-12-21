//
//  TemperatureProbe.swift
//  HACCPPocket
//
//  Une sonde sans fil associée à une enceinte.
//
//  ─────────────────────────────────────────────────────────────────────────
//  POURQUOI DEUX MODÈLES ET PAS UN
//  ─────────────────────────────────────────────────────────────────────────
//
//  Une sonde qui mesure toutes les cinq minutes produit 288 valeurs par jour.
//  Dix enceintes, et c'est près de 3 000 lignes quotidiennes. Les verser
//  telles quelles dans le registre de températures le rendrait illisible —
//  or un registre illisible ne protège personne lors d'un contrôle.
//
//  D'où la séparation :
//
//    · `ProbeSample` garde la mesure brute. C'est la matière de la courbe,
//      purgeable au bout de quatre-vingt-dix jours.
//
//    · `TemperatureReading` reste le registre réglementaire. Il ne reçoit
//      que ce qui a un sens pour un inspecteur : la synthèse du matin, celle
//      du soir, et chaque sortie de plage avec son action corrective.
//
//  La sonde nourrit le registre, elle ne le remplace pas. Et c'est toujours
//  un opérateur nommé qui valide — le règlement 852/2004 veut un responsable
//  identifié, pas un capteur.
//

import Foundation
import SwiftData

@Model
final class TemperatureProbe {

    /// Numéro de série gravé dans le micrologiciel. C'est lui qui identifie
    /// la sonde, et non l'UUID Bluetooth : iOS attribue à chaque appareil un
    /// UUID qui lui est propre et qui change à la réinstallation de l'app.
    var serial: String = ""

    /// Nom diffusé, par exemple « HACCP-C456 ».
    var advertisedName: String = ""

    /// Nom donné par le cuisinier : « Chambre froide viande ».
    var label: String = ""

    /// Dernier identifiant CoreBluetooth connu, pour reconnecter sans
    /// rescanner. Simple raccourci : il peut devenir caduc.
    var peripheralUUID: String = ""

    var pairedAt: Date = Date.now
    var lastSeenAt: Date?

    /// Dernière valeur reçue, en degrés.
    var lastValue: Double = 0

    var batteryPercent: Int = -1       // -1 : inconnue

    /// Dernière humidité reçue. `nil` tant qu'aucune sonde v2 n'a parlé.
    var lastHumidity: Double?

    /// Vrai dès qu'une trame a porté une humidité : c'est ainsi qu'on sait
    /// qu'un hygromètre est présent, et non par un réglage à cocher.
    var hasHumiditySensor: Bool = false

    /// Minutes entre deux mesures, tel que réglé dans la sonde.
    var intervalMinutes: Int = 5

    /// Correction d'étalonnage en degrés, relevée contre un thermomètre de
    /// référence. La vérification périodique des sondes est une obligation,
    /// et c'est ici qu'elle se matérialise.
    var calibrationOffset: Double = 0

    /// Date de la dernière vérification contre un thermomètre étalonné.
    var verifiedAt: Date?

    var isWiFiConfigured: Bool = false

    // MARK: Surveillance des seuils

    /// Début de l'écart en cours, `nil` si l'enceinte est dans sa plage.
    ///
    /// Un écart n'est pas une alerte : il faut qu'il dure. Cette date sert à
    /// mesurer cette durée, et elle est remise à `nil` dès le retour dans la
    /// plage — un aller-retour ne confirme rien.
    var excursionStartedAt: Date?

    /// Valeur la plus défavorable atteinte pendant l'écart en cours.
    var excursionWorstValue: Double = 0

    /// Fin de l'écart, `nil` tant qu'il dure.
    ///
    /// Sans cette date, une alerte continue d'annoncer « hors plage depuis
    /// N minutes » longtemps après le retour à la normale, le compteur
    /// grossissant à chaque seconde. Une alerte qui se trompe de temps est
    /// pire qu'une alerte absente : elle apprend à ne plus la croire.
    var excursionEndedAt: Date?

    /// Date à laquelle l'alerte a été confirmée et signalée. `nil` tant que
    /// l'écart est plus court que le délai de tolérance de l'enceinte.
    var alertRaisedAt: Date?

    /// Date à laquelle l'opérateur a pris connaissance de l'alerte. Tant
    /// qu'elle est `nil`, la bannière reste à l'écran : une alerte sanitaire
    /// ne doit pas pouvoir disparaître toute seule.
    var alertAcknowledgedAt: Date?

    /// L'écart d'humidité en cours, suivi à part.
    ///
    /// Séparé de l'écart de température parce qu'une étuve peut parfaitement
    /// tenir ses 28 °C en ayant perdu sa vapeur — et c'est exactement le cas
    /// qu'il faut voir. Les mélanger masquerait l'un derrière l'autre.
    var humidityExcursionStartedAt: Date?
    var humidityAlertRaisedAt: Date?
    var humidityAlertAcknowledgedAt: Date?

    var equipment: Equipment?

    @Relationship(deleteRule: .cascade, inverse: \ProbeSample.probe)
    var samples: [ProbeSample] = []

    init(serial: String, advertisedName: String, equipment: Equipment?) {
        self.serial = serial
        self.advertisedName = advertisedName
        self.label = equipment?.name ?? advertisedName
        self.equipment = equipment
    }
}

// MARK: - Logique métier

extension TemperatureProbe {

    /// Une sonde muette depuis plus de trois fois sa période est en défaut.
    ///
    /// Trois fois et non une : une diffusion manquée arrive — porte fermée,
    /// téléphone dans une autre pièce. Trois d'affilée, non.
    var isSilent: Bool {
        guard let lastSeenAt else { return true }
        let tolerance = TimeInterval(intervalMinutes * 60 * 3)
        return Date.now.timeIntervalSince(lastSeenAt) > tolerance
    }

    var isBatteryLow: Bool { batteryPercent >= 0 && batteryPercent < 15 }

    /// La plage surveillée, héritée de l'enceinte.
    ///
    /// C'est l'enceinte qui porte les limites, jamais la sonde : la même
    /// sonde passée d'une banque réfrigérée à un congélateur doit prendre
    /// les limites de son nouveau poste, sans qu'on y pense.
    var monitoredRange: ClosedRange<Double>? {
        guard let equipment, equipment.type.supportsThresholdAlerts else { return nil }
        return equipment.acceptedRange
    }

    var alertDelayMinutes: Int {
        equipment?.type.alertDelayMinutes ?? 30
    }

    /// La plage d'humidité surveillée, héritée de l'enceinte comme pour la
    /// température, et seulement si la sonde sait la mesurer.
    var monitoredHumidityRange: ClosedRange<Double>? {
        guard hasHumiditySensor else { return nil }
        return equipment?.acceptedHumidityRange
    }

    var hasUnacknowledgedHumidityAlert: Bool {
        humidityAlertRaisedAt != nil && humidityAlertAcknowledgedAt == nil
    }

    /// Une alerte confirmée et pas encore vue par quelqu'un.
    var hasUnacknowledgedAlert: Bool {
        alertRaisedAt != nil && alertAcknowledgedAt == nil
    }

    /// Durée de l'écart : jusqu'à maintenant s'il dure, jusqu'à sa fin sinon.
    var excursionDuration: TimeInterval? {
        guard let excursionStartedAt else { return nil }
        return (excursionEndedAt ?? .now).timeIntervalSince(excursionStartedAt)
    }

    /// Vrai tant que la dernière mesure connue est hors plage.
    var isExcursionOngoing: Bool {
        excursionStartedAt != nil && excursionEndedAt == nil
    }

    /// Ce qu'on écrit dans la bannière, au bon temps.
    var excursionSummary: String? {
        guard let started = excursionStartedAt,
              let duration = excursionDuration
        else { return nil }

        let minutes = Int(duration / 60)
        let worst = AppFormatters.temperature(excursionWorstValue)

        if let ended = excursionEndedAt {
            return "\(worst) pendant \(minutes) min, terminé à "
                 + ended.formatted(date: .omitted, time: .shortened)
        }
        return "\(worst) depuis \(started.formatted(date: .omitted, time: .shortened)), "
             + "soit \(minutes) min"
    }

    /// La vérification annuelle contre un thermomètre étalonné.
    var needsVerification: Bool {
        guard let verifiedAt else { return true }
        return Date.now.timeIntervalSince(verifiedAt) > 365 * 24 * 3600
    }

    /// Ce qu'il faut dire à l'utilisateur, ou `nil` si tout va bien.
    var warning: String? {
        if hasUnacknowledgedAlert, let summary = excursionSummary {
            return (isExcursionOngoing ? "Hors plage : " : "Écart à valider : ") + summary
        }
        if hasUnacknowledgedHumidityAlert, let since = humidityExcursionStartedAt {
            let duree = Int(Date.now.timeIntervalSince(since) / 60)
            return "Humidité hors plage depuis \(duree) min"
        }
        if isSilent {
            return "Plus de signal depuis \(lastSeenAt.map(Self.elapsed) ?? "l'installation")."
        }
        if isBatteryLow { return "Batterie à \(batteryPercent) %." }
        if needsVerification { return "À vérifier contre un thermomètre étalonné." }
        return nil
    }

    private static func elapsed(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "fr_FR")
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: .now)
    }
}
