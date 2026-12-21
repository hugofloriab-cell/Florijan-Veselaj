//
//  ProbeProtocol.swift
//  HACCPPocket
//
//  Le format des trames de la sonde, et rien d'autre.
//
//  ─────────────────────────────────────────────────────────────────────────
//  CE FICHIER EST LA TRADUCTION D'UN CONTRAT ÉCRIT AILLEURS
//  ─────────────────────────────────────────────────────────────────────────
//
//  Le protocole appartient au micrologiciel (`sonde-haccp.ino`) et il est
//  décrit dans son `PROTOCOLE-BLE.md`. Ce fichier n'en est que le miroir
//  Swift : toute évolution part de là-bas et arrive ici, jamais l'inverse.
//
//  Trois règles s'en déduisent, et elles ont toutes été apprises en se
//  trompant :
//
//    · TOUT EST PETIT-BOUTISTE. Le micrologiciel écrit `p[0] = v & 0xFF`.
//      Lire en gros-boutiste donne des températures plausibles mais fausses,
//      ce qui est le pire des cas : personne ne le remarque.
//
//    · LES DONNÉES CONSTRUCTEUR SONT DANS LA RÉPONSE AU SCAN, pas dans
//      l'annonce, parce que l'UUID 128 bits occupe déjà 18 des 31 octets.
//      iOS fusionne les deux lors d'un scan actif, donc elles arrivent
//      quand même dans `advertisementData` — mais seulement en scan actif.
//
//    · −32768 N'EST PAS UNE TEMPÉRATURE. C'est le code « capteur muet ». Un
//      client qui l'oublie trace une chambre froide à −327,68 °C.
//

import CoreBluetooth
import Foundation

enum ProbeProtocol {

    // MARK: - Identifiants

    /// L'UUID est dans la trame d'annonce elle-même, ce qui autorise le scan
    /// filtré en arrière-plan — le seul qu'iOS accepte hors premier plan.
    static let service = CBUUID(string: "E9EA0001-6D2C-4F8B-9A35-0B7C1D4E5F60")
    static let stateCharacteristic   = CBUUID(string: "E9EA0002-6D2C-4F8B-9A35-0B7C1D4E5F60")
    static let historyCharacteristic = CBUUID(string: "E9EA0003-6D2C-4F8B-9A35-0B7C1D4E5F60")
    static let commandCharacteristic = CBUUID(string: "E9EA0004-6D2C-4F8B-9A35-0B7C1D4E5F60")

    static let version: UInt8 = 1

    /// Le code « pas de mesure », à ne jamais confondre avec −327,68 °C.
    static let invalidTemperature: Int16 = -32768

    /// Son équivalent pour l'humidité, qui circule en centièmes de
    /// pour-cent et ne dépasse donc jamais 10000. Un client qui l'oublie
    /// affiche une étuve à 655,35 % HR.
    static let invalidHumidity: UInt16 = 0xFFFF

    // MARK: - Drapeaux

    struct Flags: OptionSet, Sendable {
        let rawValue: UInt8

        static let clockSet         = Flags(rawValue: 0x01)
        static let temperatureAlert = Flags(rawValue: 0x02)
        static let lowBattery       = Flags(rawValue: 0x04)
        /// Le tampon a fait le tour sans synchronisation : des relevés sont
        /// perdus. C'est un trou dans le registre, et il doit se voir.
        static let bufferOverflowed = Flags(rawValue: 0x08)
        static let sensorDown       = Flags(rawValue: 0x10)
        /// Quelqu'un vient de passer l'aimant ou d'appuyer sur le bouton.
        static let manualWake       = Flags(rawValue: 0x20)
        /// Le capteur d'humidité est muet — distinct de celui de température.
        static let humiditySensorDown = Flags(rawValue: 0x40)
        static let humidityAlert      = Flags(rawValue: 0x80)
    }

    // MARK: - Commandes

    enum Command {
        case setClock(Date)
        case dumpHistory(from: UInt16)
        case acknowledge(upTo: UInt16)
        case setInterval(minutes: UInt8)
        case setOffset(centidegrees: Int16)
        case setThresholds(min: Int16, max: Int16)
        case setHumidityThresholds(min: UInt16, max: UInt16)
        case stayAwake
        case setLocation(String)

        var data: Data {
            var out = Data()
            switch self {
            case .setClock(let date):
                out.append(0x01)
                out.append(littleEndian: UInt32(max(0, date.timeIntervalSince1970)))
            case .dumpHistory(let from):
                out.append(0x02)
                out.append(littleEndian: from)
            case .acknowledge(let upTo):
                out.append(0x03)
                out.append(littleEndian: upTo)
            case .setInterval(let minutes):
                out.append(0x04)
                out.append(min(240, max(1, minutes)))
            case .setOffset(let centi):
                out.append(0x05)
                out.append(littleEndian: UInt16(bitPattern: centi))
            case .setThresholds(let low, let high):
                out.append(0x06)
                out.append(littleEndian: UInt16(bitPattern: low))
                out.append(littleEndian: UInt16(bitPattern: high))
            case .setHumidityThresholds(let low, let high):
                out.append(0x09)
                out.append(littleEndian: low)
                out.append(littleEndian: high)
            case .stayAwake:
                out.append(0x07)
            case .setLocation(let name):
                out.append(0x08)
                // Seize octets au maximum : le micrologiciel tronque au-delà,
                // et tronquer de l'UTF-8 au milieu d'un caractère accentué
                // produirait du charabia dans la fiche.
                out.append(Self.truncatedUTF8(name, limit: 16))
            }
            return out
        }

        private static func truncatedUTF8(_ text: String, limit: Int) -> Data {
            var out = Data()
            for character in text {
                let piece = Data(String(character).utf8)
                guard out.count + piece.count <= limit else { break }
                out.append(piece)
            }
            return out
        }
    }

    // MARK: - Ce que diffuse la sonde

    /// Les neuf octets de données constructeur, lisibles sans se connecter.
    ///
    /// C'est ce qui permet de voir la température de toutes les sondes d'un
    /// coup, en passant dans le couloir, sans ouvrir une seule connexion.
    struct Broadcast: Sendable {
        let centidegrees: Int16
        let batteryPercent: UInt8
        let pending: UInt16
        let flags: Flags
        /// Absente des sondes v1, d'où l'optionnel : « pas de capteur » et
        /// « capteur en panne » ne sont pas la même chose, et aucun des deux
        /// n'est zéro pour cent.
        let humidityCentis: UInt16?

        /// `nil` quand le capteur est muet : il n'y a alors pas de valeur,
        /// et inventer un zéro serait pire que ne rien dire.
        var celsius: Double? {
            centidegrees == ProbeProtocol.invalidTemperature
                ? nil : Double(centidegrees) / 100
        }

        var humidity: Double? {
            guard let humidityCentis,
                  humidityCentis != ProbeProtocol.invalidHumidity
            else { return nil }
            return Double(humidityCentis) / 100
        }

        init?(manufacturerData data: Data) {
            // 0xFFFF : identifiant d'usage privé, écrit en petit-boutiste.
            //
            // La version n'est pas vérifiée : c'est la LONGUEUR qui dit le
            // format. Un champ de version se désynchronise le jour où
            // quelqu'un oublie de l'incrémenter, une longueur jamais — et
            // une sonde v1 doit continuer de fonctionner telle quelle.
            guard data.count >= 9,
                  data[data.startIndex] == 0xFF,
                  data[data.startIndex + 1] == 0xFF,
                  data[data.startIndex + 2] >= 1
            else { return nil }

            let b = [UInt8](data)
            centidegrees   = Int16(bitPattern: UInt16(b[3]) | UInt16(b[4]) << 8)
            batteryPercent = b[5]
            pending        = UInt16(b[6]) | UInt16(b[7]) << 8
            flags          = Flags(rawValue: b[8])
            humidityCentis = b.count >= 11 ? UInt16(b[9]) | UInt16(b[10]) << 8 : nil
        }
    }

    /// Les vingt octets de la caractéristique d'état.
    struct State: Sendable {
        let flags: Flags
        let millivolts: UInt16
        let batteryPercent: UInt8
        let intervalMinutes: UInt8
        let lastCentidegrees: Int16
        let pending: UInt16
        /// Horloge propre de la sonde, en secondes depuis sa mise sous
        /// tension. C'est la référence qui date tout l'historique.
        let ticks: UInt32
        let unixReference: UInt32
        let offsetCentidegrees: Int16
        let humidityCentis: UInt16?

        var celsius: Double? {
            lastCentidegrees == ProbeProtocol.invalidTemperature
                ? nil : Double(lastCentidegrees) / 100
        }

        var humidity: Double? {
            guard let humidityCentis,
                  humidityCentis != ProbeProtocol.invalidHumidity
            else { return nil }
            return Double(humidityCentis) / 100
        }

        init?(_ data: Data) {
            guard data.count >= 20, data[data.startIndex] >= 1 else { return nil }
            let b = [UInt8](data)

            flags              = Flags(rawValue: b[1])
            millivolts         = UInt16(b[2]) | UInt16(b[3]) << 8
            batteryPercent     = b[4]
            intervalMinutes    = b[5]
            lastCentidegrees   = Int16(bitPattern: UInt16(b[6]) | UInt16(b[7]) << 8)
            pending            = UInt16(b[8]) | UInt16(b[9]) << 8
            ticks              = UInt32(b[10]) | UInt32(b[11]) << 8
                               | UInt32(b[12]) << 16 | UInt32(b[13]) << 24
            unixReference      = UInt32(b[14]) | UInt32(b[15]) << 8
                               | UInt32(b[16]) << 16 | UInt32(b[17]) << 24
            offsetCentidegrees = Int16(bitPattern: UInt16(b[18]) | UInt16(b[19]) << 8)
            humidityCentis     = b.count >= 22 ? UInt16(b[20]) | UInt16(b[21]) << 8 : nil
        }
    }

    /// Un paquet d'historique : un index de départ, un nombre, puis les
    /// relevés. Un paquet annonçant zéro relevé marque la fin du déversement.
    struct HistoryPacket: Sendable {
        let startIndex: UInt16
        let records: [Record]

        var isTerminator: Bool { records.isEmpty }

        struct Record: Sendable {
            let ticks: UInt32
            let centidegrees: Int16
            let batteryPercent: UInt8
            let flags: Flags
            let humidityCentis: UInt16?

            var celsius: Double? {
                centidegrees == ProbeProtocol.invalidTemperature
                    ? nil : Double(centidegrees) / 100
            }

            var humidity: Double? {
                guard let humidityCentis,
                      humidityCentis != ProbeProtocol.invalidHumidity
                else { return nil }
                return Double(humidityCentis) / 100
            }
        }

        init?(_ data: Data) {
            guard data.count >= 4 else { return nil }
            let b = [UInt8](data)

            startIndex = UInt16(b[0]) | UInt16(b[1]) << 8
            let count = Int(UInt16(b[2]) | UInt16(b[3]) << 8)

            guard count > 0 else { records = []; return }

            // Le pas se DÉDUIT du paquet : 8 octets sans humidité, 10 avec.
            // L'application n'a donc rien à savoir de la version de la
            // sonde, et un futur enregistrement plus large passera sans
            // qu'on y touche.
            let stride = (b.count - 4) / count
            guard stride >= 8, 4 + count * stride <= b.count else { return nil }

            records = (0..<count).map { k in
                let o = 4 + k * stride
                return Record(
                    ticks: UInt32(b[o]) | UInt32(b[o + 1]) << 8
                         | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24,
                    centidegrees: Int16(bitPattern: UInt16(b[o + 4]) | UInt16(b[o + 5]) << 8),
                    batteryPercent: b[o + 6],
                    flags: Flags(rawValue: b[o + 7]),
                    humidityCentis: stride >= 10
                        ? UInt16(b[o + 8]) | UInt16(b[o + 9]) << 8
                        : nil
                )
            }
        }
    }

    // MARK: - Dater un relevé

    /// Transforme l'horloge interne de la sonde en date réelle.
    ///
    /// La sonde compte des secondes depuis sa mise sous tension, sans savoir
    /// quel jour on est. On pourrait lui régler une heure (commande 0x01) et
    /// s'en servir — mais son oscillateur dérive, et la référence vieillit.
    ///
    /// On fait donc le calcul dans l'autre sens : l'écart entre l'horloge de
    /// la sonde au moment de la lecture et celle du relevé donne son âge, et
    /// l'âge soustrait de maintenant donne la date. Aucune dérive ne
    /// s'accumule, et il n'y a rien à resynchroniser.
    static func date(ofTicks ticks: UInt32, currentTicks: UInt32, readAt: Date = .now) -> Date {
        let age = currentTicks >= ticks ? TimeInterval(currentTicks - ticks) : 0
        return readAt.addingTimeInterval(-age)
    }
}

// MARK: - Petit-boutiste

private extension Data {
    mutating func append(littleEndian value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8(value >> 8))
    }

    mutating func append(littleEndian value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }
}
