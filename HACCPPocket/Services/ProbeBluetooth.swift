//
//  ProbeBluetooth.swift
//  HACCPPocket
//
//  Le lien avec les sondes sans fil.
//
//  ─────────────────────────────────────────────────────────────────────────
//  DEUX MODES, ET UN SEUL SERT TOUS LES JOURS
//  ─────────────────────────────────────────────────────────────────────────
//
//  COLLECTE — c'est le mode normal, et il ne se connecte à rien. La sonde
//  met sa mesure dans sa trame d'annonce ; l'app écoute. Pas d'appairage, pas
//  de connexion, pas de déconnexion intempestive, et surtout : dix sondes
//  sont écoutées en même temps, ce qu'une connexion ne permettrait pas.
//
//  APPAIRAGE — deux minutes, après un appui sur le bouton de la sonde. C'est
//  le seul moment où l'app se connecte vraiment : pour lire le numéro de
//  série, régler la période, poser les identifiants Wi-Fi et récupérer
//  l'historique accumulé.
//
//  ─────────────────────────────────────────────────────────────────────────
//  POURQUOI LE FILTRE PAR UUID DE SERVICE N'EST PAS NÉGOCIABLE
//  ─────────────────────────────────────────────────────────────────────────
//
//  iOS n'autorise le scan en arrière-plan que filtré sur des UUID de service
//  précis : `scanForPeripherals(withServices: nil)` ne rend rien dès que
//  l'app n'est plus au premier plan. Or une app de cuisine passe sa journée
//  en arrière-plan. D'où l'UUID 0xFFE0 dans la trame, et le mode
//  « bluetooth-central » dans les capacités du projet.
//
//  Effet de bord heureux du sommeil profond : entre deux réveils la sonde
//  disparaît complètement, donc iOS la redécouvre à chaque fois. On reçoit
//  ses mesures en arrière-plan sans avoir à demander les doublons, qui eux
//  sont ignorés hors premier plan.
//

import CoreBluetooth
import Foundation
import NetworkExtension
import Observation

// MARK: - Ce qui circule

/// Une mesure, telle que l'app la comprend.
struct ProbeReadingData: Sendable, Identifiable {
    var id: String { "\(serial)-\(sequence)" }

    let serial: String
    let measuredAt: Date
    let value: Double
    let quality: SampleQuality
    let sequence: Int
    let isBackfilled: Bool
}

/// Une sonde vue pendant un scan d'appairage.
struct DiscoveredProbe: Identifiable, Sendable {
    let id: UUID                  // identifiant CoreBluetooth
    let name: String
    let rssi: Int
    let isPairingMode: Bool

    /// Bon signal à moins de dix mètres. Sert à trier : la sonde qu'on tient
    /// en main doit arriver en tête, pas celle du voisin.
    var signalLabel: String {
        switch rssi {
        case (-55)...:    "Très proche"
        case (-70)..<(-55): "Proche"
        default:          "Éloignée"
        }
    }
}

/// Ce qu'on écrit dans la sonde pendant l'appairage.
struct ProbeSettings: Sendable {
    var ssid: String = ""
    var password: String = ""
    var serverURL: String = ""
    var intervalMinutes: Int = 5
    var calibrationOffset: Double = 0
    var clearBuffer: Bool = false

    /// La plage surveillée, telle que la porte l'enceinte. `nil` désactive
    /// la surveillance — le cas d'une cellule de refroidissement, hors plage
    /// par construction pendant tout son cycle.
    var range: ClosedRange<Double>?

    /// Minutes d'écart continu avant que la sonde confirme l'alerte.
    var alertDelayMinutes: Int = 30
}

// MARK: - Le gestionnaire

@MainActor
@Observable
final class ProbeBluetooth: NSObject {

    // Diffusion : UUID 16 bits présent dans chaque trame d'annonce.
    static let broadcastService = CBUUID(string: "FFE0")

    // Configuration : service 128 bits, visible seulement en appairage.
    static let configService  = CBUUID(string: "7F2C1A00-9B3E-4D51-8A16-0C5F7E2B4D90")
    static let settingsChar   = CBUUID(string: "7F2C1A01-9B3E-4D51-8A16-0C5F7E2B4D90")
    static let historyChar    = CBUUID(string: "7F2C1A02-9B3E-4D51-8A16-0C5F7E2B4D90")
    static let stateChar      = CBUUID(string: "7F2C1A03-9B3E-4D51-8A16-0C5F7E2B4D90")

    enum Availability {
        case starting, unauthorized, off, ready

        var message: String? {
            switch self {
            case .starting:     nil
            case .unauthorized: "Autorisez le Bluetooth dans Réglages pour lire les sondes."
            case .off:          "Activez le Bluetooth pour lire les sondes."
            case .ready:        nil
            }
        }
    }

    private(set) var availability: Availability = .starting
    private(set) var isCollecting = false

    /// Sondes vues pendant un appairage, la plus proche en tête.
    private(set) var discovered: [DiscoveredProbe] = []

    /// Où en est l'appairage en cours.
    private(set) var pairingStatus: String?
    private(set) var pairedSerial: String?
    private(set) var pairedInterval: Int = 5
    private(set) var pairedOffset: Double = 0
    private(set) var pairedBattery: Int = -1

    /// Appelé à chaque mesure reçue en direct.
    var onReading: ((ProbeReadingData) -> Void)?

    /// Appelé une fois, avec tout l'historique récupéré à l'appairage.
    ///
    /// Séparé du direct à dessein : un écart ne se juge que sur une suite de
    /// mesures, et l'historique arrive d'un bloc. Le traiter mesure par
    /// mesure ferait manquer les épisodes de la nuit.
    var onHistory: (([ProbeReadingData]) -> Void)?

    // MARK: Interne

    @ObservationIgnored private var central: CBCentralManager?
    @ObservationIgnored private var connected: CBPeripheral?
    @ObservationIgnored private var settingsCharacteristic: CBCharacteristic?
    @ObservationIgnored private var pendingSettings: ProbeSettings?
    @ObservationIgnored private var historyBuffer: [ProbeReadingData] = []
    @ObservationIgnored private var isPairingScan = false

    /// Dernière séquence intégrée par sonde. La sonde rediffuse la même
    /// mesure pendant trois secondes : sans ce filtre, une mesure unique
    /// arriverait trente fois.
    @ObservationIgnored private var lastSequence: [String: Int] = [:]

    override init() {
        super.init()
    }

    /// À appeler une fois, au démarrage. Déclenche la demande d'autorisation.
    func start() {
        guard central == nil else { return }
        central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionShowPowerAlertKey: false]
        )
    }

    // MARK: - Collecte

    func startCollecting() {
        guard let central, central.state == .poweredOn else { return }
        isPairingScan = false
        isCollecting = true
        central.scanForPeripherals(
            withServices: [Self.broadcastService],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    func stopCollecting() {
        isCollecting = false
        central?.stopScan()
    }

    /// Remet les compteurs à zéro : utile après une remise à zéro de sonde,
    /// dont la séquence repart de 1 et paraîtrait donc déjà connue.
    func forgetSequences() {
        lastSequence.removeAll()
    }

    // MARK: - Appairage

    /// Cherche les sondes en attente d'appairage.
    ///
    /// Elles ne répondent que dans les deux minutes qui suivent un appui sur
    /// leur bouton : c'est la seule barrière qui protège le mot de passe du
    /// Wi-Fi, et c'est la bonne. Qui n'a pas la sonde en main n'écrit rien.
    func startPairingScan() {
        guard let central, central.state == .poweredOn else { return }
        discovered.removeAll()
        pairingStatus = "Recherche…"
        isPairingScan = true
        central.scanForPeripherals(
            withServices: [Self.configService],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    func stopPairingScan() {
        isPairingScan = false
        central?.stopScan()
        if isCollecting { startCollecting() }
    }

    func pair(_ probe: DiscoveredProbe, settings: ProbeSettings) {
        guard let central,
              let peripheral = central.retrievePeripherals(withIdentifiers: [probe.id]).first
        else {
            pairingStatus = "Sonde introuvable, recommencez."
            return
        }

        central.stopScan()
        isPairingScan = false

        pendingSettings = settings
        historyBuffer.removeAll()
        connected = peripheral
        peripheral.delegate = self
        pairingStatus = "Connexion…"
        central.connect(peripheral)
    }

    func cancelPairing() {
        if let connected { central?.cancelPeripheralConnection(connected) }
        connected = nil
        pendingSettings = nil
        pairingStatus = nil
        if isCollecting { startCollecting() }
    }

    // MARK: - Le Wi-Fi courant de l'iPhone

    /// Le SSID du réseau auquel l'iPhone est connecté.
    ///
    /// Évite de faire taper un nom de réseau à un cuisinier debout devant une
    /// chambre froide. Le mot de passe, lui, iOS ne le donnera jamais : il
    /// faut le saisir une fois, et l'app le garde pour les sondes suivantes.
    ///
    /// Demande la capacité « Access WiFi Information » et l'autorisation de
    /// localisation. Sans elles, rend `nil` — on retombe sur la saisie
    /// manuelle, ce qui marche aussi.
    static func currentSSID() async -> String? {
        await withCheckedContinuation { continuation in
            NEHotspotNetwork.fetchCurrent { network in
                continuation.resume(returning: network?.ssid)
            }
        }
    }

    // MARK: - Décodage de la trame d'annonce

    /// Les douze octets de données de service. Toute trame d'une autre
    /// longueur ou d'une autre version est ignorée : un appareil tiers peut
    /// très bien diffuser sur 0xFFE0.
    private struct Broadcast {
        let isPairingMode: Bool
        let hasWiFi: Bool
        let isOutOfRange: Bool      // écart en cours, pas encore confirmé
        let hasConfirmedAlert: Bool // écart qui dure : la sonde l'affirme
        let centidegrees: Int16
        let sequence: UInt32
        let buffered: UInt16
        let battery: UInt8
        let quality: SampleQuality

        init?(_ data: Data) {
            guard data.count >= 12, data[0] == 1 else { return nil }
            let b = [UInt8](data)

            isPairingMode     = b[1] & 0x01 != 0
            hasWiFi           = b[1] & 0x02 != 0
            isOutOfRange      = b[1] & 0x08 != 0
            hasConfirmedAlert = b[1] & 0x10 != 0
            centidegrees  = Int16(bitPattern: UInt16(b[2]) << 8 | UInt16(b[3]))
            sequence      = UInt32(b[4]) << 24 | UInt32(b[5]) << 16
                          | UInt32(b[6]) << 8  | UInt32(b[7])
            buffered      = UInt16(b[8]) << 8 | UInt16(b[9])
            battery       = b[10]
            quality       = SampleQuality(rawValue: Int(b[11])) ?? .ok
        }
    }

    /// Huit octets par enregistrement d'historique.
    private static func decodeHistory(_ data: Data, serial: String, baseSequence: Int)
        -> [ProbeReadingData] {

        var out: [ProbeReadingData] = []
        let now = Date.now
        let count = data.count / 8

        for i in 0..<count {
            let b = [UInt8](data[(i * 8)..<(i * 8 + 8)])

            let age = UInt32(b[0]) << 24 | UInt32(b[1]) << 16
                    | UInt32(b[2]) << 8  | UInt32(b[3])
            let centi = Int16(bitPattern: UInt16(b[4]) << 8 | UInt16(b[5]))
            let quality = SampleQuality(rawValue: Int(b[6])) ?? .ok

            // Une semaine d'âge : la sonde a redémarré, son compteur est faux.
            guard age < 7 * 24 * 3600 else { continue }

            out.append(ProbeReadingData(
                serial: serial,
                measuredAt: now.addingTimeInterval(-Double(age)),
                value: Double(centi) / 100.0,
                quality: quality,
                sequence: baseSequence + i,
                isBackfilled: true
            ))
        }
        return out
    }

    /// Construit la trame TLV attendue par le micrologiciel.
    private static func encode(_ s: ProbeSettings) -> Data {
        var data = Data()

        func append(_ type: UInt8, _ value: Data) {
            guard value.count <= 255 else { return }
            data.append(type)
            data.append(UInt8(value.count))
            data.append(value)
        }

        if !s.ssid.isEmpty,     let v = s.ssid.data(using: .utf8)     { append(1, v) }
        if !s.password.isEmpty, let v = s.password.data(using: .utf8) { append(2, v) }

        let interval = UInt16(max(1, min(240, s.intervalMinutes)))
        append(3, Data([UInt8(interval >> 8), UInt8(interval & 0xFF)]))

        let offset = Int16(clamping: Int((s.calibrationOffset * 100).rounded()))
        let raw = UInt16(bitPattern: offset)
        append(4, Data([UInt8(raw >> 8), UInt8(raw & 0xFF)]))

        if !s.serverURL.isEmpty, let v = s.serverURL.data(using: .utf8) { append(5, v) }
        if s.clearBuffer { append(6, Data()) }

        // 32767 dit à la sonde de ne surveiller aucun seuil.
        func centi(_ value: Double?) -> UInt16 {
            guard let value else { return 32767 }
            return UInt16(bitPattern: Int16(clamping: Int((value * 100).rounded())))
        }

        let low = centi(s.range?.lowerBound)
        let high = centi(s.range?.upperBound)
        append(7, Data([UInt8(low >> 8),  UInt8(low & 0xFF)]))
        append(8, Data([UInt8(high >> 8), UInt8(high & 0xFF)]))

        let delay = UInt16(max(0, min(720, s.alertDelayMinutes)))
        append(9, Data([UInt8(delay >> 8), UInt8(delay & 0xFF)]))

        return data
    }
}

// MARK: - CBCentralManagerDelegate

extension ProbeBluetooth: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            availability = .ready
            if isCollecting { startCollecting() }
        case .unauthorized:
            availability = .unauthorized
        case .poweredOff:
            availability = .off
        default:
            availability = .starting
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        if isPairingScan {
            let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
                ?? peripheral.name ?? "Sonde"

            let entry = DiscoveredProbe(
                id: peripheral.identifier,
                name: name,
                rssi: RSSI.intValue,
                isPairingMode: true
            )

            if let index = discovered.firstIndex(where: { $0.id == entry.id }) {
                discovered[index] = entry
            } else {
                discovered.append(entry)
            }
            // La sonde qu'on tient en main doit arriver en tête.
            discovered.sort { $0.rssi > $1.rssi }
            return
        }

        guard
            let services = advertisementData[CBAdvertisementDataServiceDataKey]
                as? [CBUUID: Data],
            let payload = services[Self.broadcastService],
            let frame = Broadcast(payload)
        else { return }

        // Le nom diffusé porte le numéro de série : « HACCP-C456 ».
        let serial = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name ?? peripheral.identifier.uuidString

        // La sonde rediffuse trois secondes : on ne garde que du nouveau.
        let sequence = Int(frame.sequence)
        guard sequence > (lastSequence[serial] ?? -1) else { return }
        lastSequence[serial] = sequence

        onReading?(ProbeReadingData(
            serial: serial,
            measuredAt: .now,
            value: Double(frame.centidegrees) / 100.0,
            quality: frame.quality,
            sequence: sequence,
            isBackfilled: false
        ))
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        pairingStatus = "Lecture de la sonde…"
        peripheral.discoverServices([Self.configService])
    }

    func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        pairingStatus = "Connexion impossible. Rappuyez sur le bouton de la sonde."
        connected = nil
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        connected = nil
        settingsCharacteristic = nil
        if isCollecting { startCollecting() }
    }
}

// MARK: - CBPeripheralDelegate

extension ProbeBluetooth: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.configService })
        else {
            pairingStatus = "Cette sonde ne répond pas au bon protocole."
            return
        }
        peripheral.discoverCharacteristics(
            [Self.settingsChar, Self.historyChar, Self.stateChar],
            for: service
        )
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case Self.stateChar:
                peripheral.readValue(for: characteristic)
            case Self.settingsChar:
                settingsCharacteristic = characteristic
            case Self.historyChar:
                peripheral.setNotifyValue(true, for: characteristic)
            default:
                break
            }
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard let data = characteristic.value else { return }

        switch characteristic.uuid {

        case Self.stateChar:
            guard data.count >= 12, data[0] == 1 else { return }
            let b = [UInt8](data)
            let serialValue = UInt32(b[1]) << 24 | UInt32(b[2]) << 16
                            | UInt32(b[3]) << 8  | UInt32(b[4])

            pairedSerial   = String(format: "HACCP-%04X", serialValue & 0xFFFF)
            pairedInterval = Int(UInt16(b[5]) << 8 | UInt16(b[6]))
            pairedOffset   = Double(Int16(bitPattern: UInt16(b[7]) << 8 | UInt16(b[8]))) / 100
            pairedBattery  = b[9] == 0xFF ? -1 : Int(b[9])

            // Les réglages ne partent qu'une fois la sonde identifiée :
            // écrire à l'aveugle risquerait de configurer la voisine.
            if let settings = pendingSettings, let characteristic = settingsCharacteristic {
                pairingStatus = "Envoi des réglages…"
                peripheral.writeValue(
                    Self.encode(settings),
                    for: characteristic,
                    type: .withResponse
                )
            }

        case Self.historyChar:
            // Paquet vide : l'historique est terminé.
            guard !data.isEmpty else {
                let collected = historyBuffer
                historyBuffer.removeAll()
                if !collected.isEmpty { onHistory?(collected) }
                pairingStatus = collected.isEmpty
                    ? "Sonde associée."
                    : "Sonde associée. \(collected.count) mesures récupérées."
                if let connected { central?.cancelPeripheralConnection(connected) }
                return
            }

            let serial = pairedSerial ?? peripheral.name ?? "?"
            historyBuffer += Self.decodeHistory(
                data,
                serial: serial,
                baseSequence: historyBuffer.count
            )
            pairingStatus = "Récupération de l'historique… \(historyBuffer.count)"

        default:
            break
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error {
            pairingStatus = "Réglages refusés : \(error.localizedDescription)"
        } else {
            pairingStatus = "Réglages enregistrés. Récupération de l'historique…"
        }
    }
}
