//
//  ProbeBluetooth.swift
//  HACCPPocket
//
//  Le lien avec les sondes.
//
//  ─────────────────────────────────────────────────────────────────────────
//  DEUX CANAUX, DEUX RÔLES, ET IL NE FAUT PAS LES CONFONDRE
//  ─────────────────────────────────────────────────────────────────────────
//
//  L'ANNONCE donne la température du moment, sans connexion. Dix sondes sont
//  lues en même temps, en passant dans le couloir. C'est ce qui s'affiche à
//  l'écran — et ce n'est JAMAIS enregistré au registre : une annonce n'a pas
//  d'horodatage fiable, elle se répète, et rien ne garantit qu'on les a
//  toutes vues.
//
//  L'HISTORIQUE est la source de vérité. La sonde garde ses relevés jusqu'à
//  ce qu'on les acquitte ; l'application se connecte, les lit, les range,
//  puis seulement acquitte. Si la connexion tombe au milieu, rien n'est
//  perdu : on recommencera.
//
//  ─────────────────────────────────────────────────────────────────────────
//  L'ACQUITTEMENT EST LA SEULE OPÉRATION DESTRUCTRICE DU PROTOCOLE
//  ─────────────────────────────────────────────────────────────────────────
//
//  La commande 0x03 fait oublier ses relevés à la sonde. Elle ne part donc
//  qu'une fois les mesures écrites en base, jamais avant. L'oublier serait
//  pire : le tampon fait 512 relevés, soit dix jours à trente minutes, après
//  quoi la sonde écrase les plus anciens et lève TAMPON_PLEIN. Un registre
//  troué, sans que personne ne l'ait demandé.
//

import CoreBluetooth
import Foundation
import Observation

// MARK: - Ce qui remonte

/// L'état courant d'une sonde, lu dans son annonce. Pour l'affichage.
struct ProbeStatus: Sendable {
    let serial: String
    let celsius: Double?
    /// `nil` sur une sonde sans hygromètre comme sur un hygromètre en panne.
    let humidity: Double?
    /// Vrai dès que la trame porte un champ d'humidité, même invalide :
    /// c'est ce qui distingue « pas de capteur » de « capteur muet ».
    let carriesHumidity: Bool
    let batteryPercent: Int
    let pending: Int
    let flags: ProbeProtocol.Flags
    let seenAt: Date
}

/// Un relevé daté, venu de l'historique. Pour le registre.
struct ProbeReadingData: Sendable, Identifiable {
    var id: String { "\(serial)-\(measuredAt.timeIntervalSince1970)" }

    let serial: String
    let measuredAt: Date
    let value: Double
    let humidity: Double?
    let quality: SampleQuality
    let batteryPercent: Int
}

/// Une sonde vue pendant un scan.
struct DiscoveredProbe: Identifiable, Sendable {
    let id: UUID
    let name: String
    let rssi: Int
    let celsius: Double?
    let humidity: Double?
    let isManualWake: Bool

    var signalLabel: String {
        switch rssi {
        case (-55)...:      "Très proche"
        case (-70)..<(-55): "Proche"
        default:            "Éloignée"
        }
    }
}

/// Ce qu'on écrit dans la sonde. Le Wi-Fi n'y figure pas : il se règle dans
/// `config.h` à la compilation du micrologiciel, pas par radio.
struct ProbeSettings: Sendable {
    var intervalMinutes: Int?
    var calibrationOffset: Double?
    var range: ClosedRange<Double>?

    /// Plage d'humidité, en pour-cent. Une sonde v1 ne connaît pas la
    /// commande 0x09 et la laisse simplement tomber : rien à tester ici.
    var humidityRange: ClosedRange<Double>?

    var locationName: String?
}

// MARK: - Le gestionnaire

@MainActor
@Observable
final class ProbeBluetooth: NSObject {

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

    /// L'unique collecteur de l'application.
    ///
    /// Il ne peut pas vivre dans un écran. Une sonde annonce quelques
    /// secondes toutes les minutes : si l'écoute s'arrête dès qu'on quitte
    /// l'onglet Températures — c'est-à-dire presque tout le temps — les
    /// relevés s'accumulent dans la sonde et personne ne vient les chercher.
    static let shared = ProbeBluetooth()

    /// L'identifiant qui permet à iOS de relancer l'application en arrière-plan
    /// quand une sonde réapparaît, même si elle a été fermée entre-temps.
    private static let restoreIdentifier = "haccp.probes.central"

    private(set) var availability: Availability = .starting

    /// Ce qu'on VEUT écouter, indépendamment de ce que la radio sait faire à
    /// cet instant.
    ///
    /// La distinction n'est pas cosmétique : un `CBCentralManager` naît en
    /// `.unknown` et ne passe `.poweredOn` qu'une fraction de seconde plus
    /// tard. Un `start()` suivi d'un `startCollecting()` dans le même tour de
    /// boucle trouve donc toujours la radio éteinte. Si l'intention n'est pas
    /// mémorisée à ce moment-là, le relais branché sur le changement d'état
    /// ne sait pas qu'il devait repartir, et plus rien ne scanne jamais.
    private(set) var isCollecting = false
    private(set) var isPairingScan = false
    private(set) var discovered: [DiscoveredProbe] = []
    private(set) var syncStatus: String?
    private(set) var syncingSerial: String?

    /// Annonce reçue : température du moment, batterie, drapeaux.
    var onStatus: ((ProbeStatus) -> Void)?

    /// Historique complet d'une sonde. **Doit avoir rangé les mesures quand
    /// la fermeture rend la main** : l'acquittement part juste après.
    var onHistory: ((String, [ProbeReadingData]) -> Void)?

    /// Va chercher l'historique dès qu'une sonde annonce des relevés en
    /// attente. C'est le fonctionnement normal : le cuisinier n'a rien à
    /// demander, il lui suffit de passer à portée.
    var automaticSync = true

    // MARK: Interne

    @ObservationIgnored private var central: CBCentralManager?
    @ObservationIgnored private var session: SyncSession?
    @ObservationIgnored private var lastSync: [String: Date] = [:]

    /// Le garde-fou de la connexion.
    ///
    /// `CBCentralManager.connect()` N'A PAS DE DÉLAI D'EXPIRATION : iOS
    /// retente indéfiniment, sans jamais rappeler. Si la sonde se rendort
    /// pendant qu'on l'appelle — ce qui arrive forcément, sa fenêtre radio
    /// ne dure que quelques secondes — ni `didConnect` ni `didFailToConnect`
    /// ne se déclenchent, et la session reste ouverte pour toujours. Tout
    /// s'arrête alors : la synchronisation automatique, le bouton, un
    /// nouvel appairage, puisque chacun exige `session == nil`.
    @ObservationIgnored private var connectionTimeout: Task<Void, Never>?

    /// Au-delà, on considère que la sonde s'est rendormie.
    ///
    /// Quinze secondes : une fenêtre d'annonce en dure quinze aussi, donc
    /// une sonde qui ne répond pas dans ce délai ne répondra plus.
    private static let connectionDeadline: Duration = .seconds(15)

    /// Dernier identifiant CoreBluetooth vu pour chaque sonde, et quand.
    ///
    /// Une sonde ne se laisse joindre que pendant sa fenêtre radio. Savoir
    /// qu'elle vient de parler, c'est savoir qu'on peut encore l'appeler —
    /// au-delà de quelques secondes, elle dort et la connexion échouera.
    @ObservationIgnored private var lastSeen: [String: (id: UUID, at: Date)] = [:]

    /// Sondes vues pendant l'appairage dont l'annonce ne portait pas l'UUID
    /// de service. Elles marcheront au premier plan, jamais en arrière-plan.
    private(set) var advertisesWithoutService: Set<String> = []

    /// Une session de récupération en cours.
    private final class SyncSession {
        let peripheral: CBPeripheral
        var serial: String
        var settings: ProbeSettings
        var command: CBCharacteristic?
        var state: ProbeProtocol.State?
        var records: [ProbeProtocol.HistoryPacket.Record] = []
        var lastIndex: Int = -1
        var isPairing: Bool

        init(peripheral: CBPeripheral, serial: String, settings: ProbeSettings, isPairing: Bool) {
            self.peripheral = peripheral
            self.serial = serial
            self.settings = settings
            self.isPairing = isPairing
        }
    }

    /// Délai minimal entre deux récupérations pour une même sonde. Une
    /// fenêtre d'annonce dure quinze secondes et se répète : sans ce verrou,
    /// l'application se reconnecterait en boucle pour rien.
    private static let syncCooldown: TimeInterval = 120

    override init() { super.init() }

    func start() {
        guard central == nil else { return }
        central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [
                CBCentralManagerOptionShowPowerAlertKey: false,
                // Sans cet identifiant, une application fermée ne redémarre
                // jamais pour une sonde : il faudrait l'ouvrir à la main
                // chaque fois qu'on repasse à portée. Avec lui, iOS la
                // relance en arrière-plan sur la première annonce reçue.
                CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier
            ]
        )
    }

    /// Coupe les liaisons que le système croit encore ouvertes.
    ///
    /// Quand l'application est tuée alors qu'elle est connectée — un
    /// `SIGKILL` du débogueur, par exemple — iOS peut garder le lien
    /// ouvert à son niveau. Or une sonde connectée n'annonce plus rien :
    /// elle devient introuvable, pour elle-même comme pour nous, sans que
    /// rien ne l'explique. On fait donc le ménage à chaque démarrage.
    private func releaseStaleLinks() {
        guard let central else { return }
        for peripheral in central.retrieveConnectedPeripherals(
            withServices: [ProbeProtocol.service]
        ) {
            central.cancelPeripheralConnection(peripheral)
        }
    }

    // MARK: - Écoute

    func startCollecting() {
        isCollecting = true
        applyScan()
    }

    func stopCollecting() {
        isCollecting = false
        applyScan()
    }

    /// Met le scan en accord avec l'intention, si la radio le permet.
    ///
    /// Un seul endroit décide : appelé au démarrage, à chaque changement
    /// d'état de la radio, et à chaque fois qu'on veut écouter ou arrêter.
    /// Tant que la radio n'est pas prête, la fonction ne fait rien — et
    /// `centralManagerDidUpdateState` la rappellera.
    private func applyScan() {
        guard let central, central.state == .poweredOn else { return }

        guard isPairingScan || isCollecting else {
            central.stopScan()
            return
        }

        // Appairage : on ne filtre PAS.
        //
        // Un scan filtré ne rend que les appareils dont l'annonce porte
        // l'UUID de service. C'est obligatoire en arrière-plan — iOS n'en
        // accepte pas d'autre — mais c'est fragile : il suffit que le paquet
        // d'annonce soit plein, ou que l'UUID voyage dans la réponse au scan,
        // pour que la sonde reste invisible alors qu'elle émet.
        //
        // Au premier plan, rien n'oblige à ce filtre. On écoute donc tout et
        // on trie nous-mêmes, sur l'UUID quand il est là, sur le nom sinon.
        central.scanForPeripherals(
            withServices: isPairingScan ? nil : [ProbeProtocol.service],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    // MARK: - Appairage

    /// Cherche les sondes à portée.
    ///
    /// Il n'y a pas de « mode appairage » : la sonde s'annonce d'elle-même à
    /// chaque fenêtre radio. Passer l'aimant, ou appuyer sur le bouton, en
    /// ouvre une de deux minutes — c'est ce qu'on demande à l'utilisateur,
    /// non parce que c'est obligatoire, mais pour ne pas le faire attendre
    /// le prochain réveil.
    func startPairingScan() {
        discovered.removeAll()
        syncStatus = nil
        isPairingScan = true
        applyScan()
    }

    func stopPairingScan() {
        isPairingScan = false
        syncStatus = nil
        applyScan()
    }

    /// Se connecte, applique les réglages, récupère l'historique, acquitte.
    func pair(_ probe: DiscoveredProbe, settings: ProbeSettings) {
        connect(identifier: probe.id, serial: probe.name, settings: settings, isPairing: true)
    }

    /// Renvoie des réglages à une sonde déjà connue, à sa prochaine fenêtre.
    func push(_ settings: ProbeSettings, toSerialNamed serial: String) {
        pendingSettings[serial] = settings
    }

    @ObservationIgnored private var pendingSettings: [String: ProbeSettings] = [:]

    /// Va chercher l'historique tout de suite, sans attendre que la sonde
    /// annonce des relevés en attente.
    ///
    /// Ne marche que si la sonde a parlé il y a peu : entre deux fenêtres
    /// elle dort, et aucune connexion n'aboutit. On le dit plutôt que de
    /// laisser tourner une tentative vouée à expirer.
    @discardableResult
    /// `settings` est optionnel plutôt que muni d'une valeur par défaut :
    /// un argument par défaut s'évalue hors de l'acteur principal, ce que
    /// la concurrence stricte signale.
    func syncNow(serial: String, settings: ProbeSettings? = nil) -> Bool {
        let settings = settings ?? ProbeSettings()
        guard let seen = lastSeen[serial],
              Date.now.timeIntervalSince(seen.at) < 30
        else {
            syncStatus = "\(serial) ne répond pas. Passez l'aimant et réessayez."
            return false
        }

        lastSync.removeValue(forKey: serial)        // on force, on n'attend pas le repos
        connect(identifier: seen.id, serial: serial, settings: settings, isPairing: false)
        return true
    }

    /// Vrai quand la sonde a parlé assez récemment pour être joignable.
    func isReachable(serial: String) -> Bool {
        guard let seen = lastSeen[serial] else { return false }
        return Date.now.timeIntervalSince(seen.at) < 30
    }

    func cancel() {
        connectionTimeout?.cancel()
        connectionTimeout = nil
        if let session { central?.cancelPeripheralConnection(session.peripheral) }
        session = nil
        syncingSerial = nil
        syncStatus = nil
    }

    private func connect(
        identifier: UUID,
        serial: String,
        settings: ProbeSettings,
        isPairing: Bool
    ) {
        guard session == nil,
              let central,
              let peripheral = central.retrievePeripherals(withIdentifiers: [identifier]).first
        else { return }

        let new = SyncSession(
            peripheral: peripheral,
            serial: serial,
            settings: settings,
            isPairing: isPairing
        )
        session = new
        syncingSerial = serial
        syncStatus = "Connexion à \(serial)…"

        peripheral.delegate = self
        central.connect(peripheral)
        armTimeout()
    }

    private func armTimeout() {
        connectionTimeout?.cancel()
        connectionTimeout = Task { [weak self] in
            try? await Task.sleep(for: Self.connectionDeadline)
            guard !Task.isCancelled else { return }
            self?.abandonConnection()
        }
    }

    /// Abandonne une connexion qui n'aboutira pas, et rend la main.
    private func abandonConnection() {
        guard let session else { return }
        central?.cancelPeripheralConnection(session.peripheral)
        let serial = session.serial
        self.session = nil
        syncingSerial = nil
        syncStatus = "\(serial) s'est rendormie. Repassez l'aimant et réessayez."
        applyScan()
    }

    private func finish(_ message: String?) {
        connectionTimeout?.cancel()
        connectionTimeout = nil
        if let session { central?.cancelPeripheralConnection(session.peripheral) }
        session = nil
        syncingSerial = nil
        syncStatus = message
    }
}

// MARK: - CBCentralManagerDelegate

extension ProbeBluetooth: CBCentralManagerDelegate {

    /// iOS rend la main après avoir relancé l'application pour nous.
    ///
    /// On ne récupère pas la session en cours : rien n'était acquitté, donc
    /// rien n'est perdu, et une connexion à moitié faite est plus dangereuse
    /// à reprendre qu'à refaire. On coupe et on se remet à écouter.
    func centralManager(
        _ central: CBCentralManager,
        willRestoreState state: [String: Any]
    ) {
        let restored = state[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        for peripheral in restored {
            peripheral.delegate = self
            central.cancelPeripheralConnection(peripheral)
        }

        session = nil
        syncingSerial = nil
        isCollecting = true
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            availability = .ready
            releaseStaleLinks()
            applyScan()
        case .unauthorized: availability = .unauthorized
        case .poweredOff:   availability = .off
        default:            availability = .starting
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let serial = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name
            ?? peripheral.identifier.uuidString

        // Les données constructeur voyagent dans la réponse au scan ; iOS les
        // fusionne avec l'annonce, mais seulement en scan actif.
        let frame = (advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data)
            .flatMap { ProbeProtocol.Broadcast(manufacturerData: $0) }

        if isPairingScan {
            let advertised = (advertisementData[CBAdvertisementDataServiceUUIDsKey]
                as? [CBUUID]) ?? []
            let carriesService = advertised.contains(ProbeProtocol.service)

            // Le nom suffit à reconnaître une sonde : le micrologiciel le
            // compose en « HACCP- » suivi des deux derniers octets de son
            // adresse Bluetooth.
            guard carriesService || serial.hasPrefix("HACCP-") else { return }

            // Une sonde trouvée au nom seul est une sonde que la collecte en
            // arrière-plan ne verra jamais, faute d'UUID dans son annonce.
            // Mieux vaut le dire que de laisser découvrir le trou plus tard.
            if !carriesService { advertisesWithoutService.insert(serial) }

            let entry = DiscoveredProbe(
                id: peripheral.identifier,
                name: serial,
                rssi: RSSI.intValue,
                celsius: frame?.celsius,
                humidity: frame?.humidity,
                isManualWake: frame?.flags.contains(.manualWake) ?? false
            )
            if let index = discovered.firstIndex(where: { $0.id == entry.id }) {
                discovered[index] = entry
            } else {
                discovered.append(entry)
            }
            // L'aimant d'abord, le signal ensuite : la sonde qu'on vient de
            // réveiller est celle qu'on tient en main.
            discovered.sort {
                $0.isManualWake == $1.isManualWake ? $0.rssi > $1.rssi : $0.isManualWake
            }
            return
        }

        guard let frame else { return }

        lastSeen[serial] = (peripheral.identifier, .now)

        onStatus?(ProbeStatus(
            serial: serial,
            celsius: frame.celsius,
            humidity: frame.humidity,
            carriesHumidity: frame.humidityCentis != nil,
            batteryPercent: Int(frame.batteryPercent),
            pending: Int(frame.pending),
            flags: frame.flags,
            seenAt: .now
        ))

        // Des relevés attendent : on va les chercher pendant que la fenêtre
        // radio est ouverte. C'est maintenant ou dans trente minutes.
        guard automaticSync, session == nil, frame.pending > 0 else { return }
        if let last = lastSync[serial],
           Date.now.timeIntervalSince(last) < Self.syncCooldown { return }

        connect(
            identifier: peripheral.identifier,
            serial: serial,
            settings: pendingSettings.removeValue(forKey: serial) ?? ProbeSettings(),
            isPairing: false
        )
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        // Connectée : le minuteur a fait son office. Le déversement, lui,
        // a ses propres garde-fous côté sonde.
        connectionTimeout?.cancel()
        connectionTimeout = nil
        syncStatus = "Lecture…"
        peripheral.discoverServices([ProbeProtocol.service])
    }

    func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        finish("Connexion impossible. Repassez l'aimant sur la sonde.")
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        // Une déconnexion en plein déversement n'a rien perdu : faute
        // d'acquittement, la sonde garde tout et on recommencera.
        connectionTimeout?.cancel()
        connectionTimeout = nil
        if session != nil { syncStatus = "Interrompu, la sonde a tout gardé." }
        session = nil
        syncingSerial = nil
        applyScan()
    }
}

// MARK: - CBPeripheralDelegate

extension ProbeBluetooth: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?
            .first(where: { $0.uuid == ProbeProtocol.service })
        else { return finish("Cette sonde ne parle pas le bon protocole.") }

        peripheral.discoverCharacteristics(
            [ProbeProtocol.stateCharacteristic,
             ProbeProtocol.historyCharacteristic,
             ProbeProtocol.commandCharacteristic],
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
            case ProbeProtocol.historyCharacteristic:
                peripheral.setNotifyValue(true, for: characteristic)
            case ProbeProtocol.commandCharacteristic:
                session?.command = characteristic
            case ProbeProtocol.stateCharacteristic:
                peripheral.setNotifyValue(true, for: characteristic)
                peripheral.readValue(for: characteristic)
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
        guard let session, let data = characteristic.value else { return }

        switch characteristic.uuid {

        case ProbeProtocol.stateCharacteristic:
            guard let state = ProbeProtocol.State(data) else { return }
            let isFirst = session.state == nil
            session.state = state
            guard isFirst, let command = session.command else { return }

            // Les réglages d'abord : si la connexion tombe pendant le
            // déversement, ils seront au moins passés.
            applySettings(session.settings, state: state, to: peripheral, command)

            // Puis le déversement, depuis le début de ce qui attend.
            syncStatus = state.pending == 0
                ? "Sonde à jour."
                : "Récupération de \(state.pending) relevés…"

            if state.pending == 0 {
                lastSync[session.serial] = .now
                finish(session.isPairing ? "Sonde associée." : nil)
            } else {
                peripheral.writeValue(
                    ProbeProtocol.Command.dumpHistory(from: 0).data,
                    for: command, type: .withResponse
                )
            }

        case ProbeProtocol.historyCharacteristic:
            guard let packet = ProbeProtocol.HistoryPacket(data) else { return }

            guard !packet.isTerminator else { return completeHistory() }

            session.records += packet.records
            session.lastIndex = Int(packet.startIndex) + packet.records.count - 1
            syncStatus = "Récupération… \(session.records.count)"

        default:
            break
        }
    }

    /// Range les relevés, puis seulement ensuite acquitte.
    ///
    /// L'ordre est tout : l'acquittement efface les relevés dans la sonde.
    /// Acquitter avant d'avoir écrit, c'est les perdre à la moindre erreur.
    private func completeHistory() {
        guard let session, let state = session.state else { return }

        let readings: [ProbeReadingData] = session.records.map { record in
            ProbeReadingData(
                serial: session.serial,
                measuredAt: ProbeProtocol.date(ofTicks: record.ticks, currentTicks: state.ticks),
                value: record.celsius ?? 0,
                humidity: record.humidity,
                quality: record.celsius == nil ? .failure
                       : (record.flags.contains(.sensorDown) ? .suspect : .ok),
                batteryPercent: Int(record.batteryPercent)
            )
        }

        onHistory?(session.serial, readings)

        if session.lastIndex >= 0, let command = session.command {
            session.peripheral.writeValue(
                ProbeProtocol.Command.acknowledge(upTo: UInt16(session.lastIndex)).data,
                for: command, type: .withResponse
            )
        }

        lastSync[session.serial] = .now

        var message = "\(readings.count) relevés récupérés."
        if state.flags.contains(.bufferOverflowed) {
            // Le tampon a débordé : il manque des mesures, et c'est un trou
            // dans le registre. Le taire serait la pire des options.
            message += " Attention : la mémoire de la sonde avait débordé, "
                     + "des relevés plus anciens sont perdus."
        }
        finish(message)
    }

    private func applySettings(
        _ settings: ProbeSettings,
        state: ProbeProtocol.State,
        to peripheral: CBPeripheral,
        _ command: CBCharacteristic
    ) {
        func send(_ c: ProbeProtocol.Command) {
            peripheral.writeValue(c.data, for: command, type: .withResponse)
        }

        // L'heure sert aux traces de la sonde, pas à dater les relevés :
        // ceux-ci sont datés par leur âge, à l'abri de toute dérive.
        send(.setClock(.now))

        if let minutes = settings.intervalMinutes, minutes != Int(state.intervalMinutes) {
            send(.setInterval(minutes: UInt8(clamping: minutes)))
        }

        if let offset = settings.calibrationOffset {
            let centi = Int16(clamping: Int((offset * 100).rounded()))
            if centi != state.offsetCentidegrees { send(.setOffset(centidegrees: centi)) }
        }

        if let range = settings.range {
            send(.setThresholds(
                min: Int16(clamping: Int((range.lowerBound * 100).rounded())),
                max: Int16(clamping: Int((range.upperBound * 100).rounded()))
            ))
        }

        if let humidityRange = settings.humidityRange {
            send(.setHumidityThresholds(
                min: UInt16(clamping: Int((humidityRange.lowerBound * 100).rounded())),
                max: UInt16(clamping: Int((humidityRange.upperBound * 100).rounded()))
            ))
        }

        if let name = settings.locationName, !name.isEmpty {
            send(.setLocation(name))
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error { syncStatus = "Refusé : \(error.localizedDescription)" }
    }
}
