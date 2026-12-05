/*
 *  sonde-haccp.ino — Sonde de température HACCP sur ESP32 + DS18B20
 *  ─────────────────────────────────────────────────────────────────────────
 *
 *  LA SONDE EST AUTONOME, LE TÉLÉPHONE N'EST QU'UN RAMASSEUR
 *
 *  Une chambre froide est le pire endroit du monde pour un signal radio :
 *  parois métalliques, porte fermée, sous-sol. Une sonde qui ne sait
 *  enregistrer que lorsqu'un téléphone l'écoute produit un registre troué,
 *  et un registre troué ne vaut rien lors d'un contrôle.
 *
 *  Donc : la sonde mesure et garde 24 h d'historique dans sa mémoire RTC,
 *  quoi qu'il arrive. Elle diffuse en BLE à chaque réveil — gratuit, trois
 *  secondes. Et elle ne monte en Wi-Fi qu'une fois par heure, parce qu'une
 *  connexion Wi-Fi coûte dix fois une diffusion BLE en énergie.
 *
 *  ─────────────────────────────────────────────────────────────────────────
 *  AUCUN HORODATAGE N'EST ÉCRIT ICI
 *
 *  L'oscillateur RTC interne de l'ESP32 dérive de plusieurs pour cent : au
 *  bout d'une semaine de sommeil, une heure « sonde » ne vaut plus une heure.
 *  Chaque enregistrement porte donc son ÂGE en secondes, et c'est le
 *  téléphone qui calcule la date absolue au moment où il le reçoit. La
 *  dérive disparaît, et il n'y a rien à resynchroniser.
 *
 *  ─────────────────────────────────────────────────────────────────────────
 *  BUDGET ÉNERGIE (18650 de 3000 mAh)
 *
 *      mesure 11 bits × 3        1,1 s
 *      diffusion BLE             3,0 s
 *      ----------------------------------
 *      éveil par cycle           4,1 s sur 300  →  1,4 %
 *      consommation moyenne      ≈ 1,1 mA       →  ≈ 110 jours
 *
 *  Le Wi-Fi horaire retire une quinzaine de jours. Mesurer toutes les
 *  minutes au lieu de cinq les diviserait par cinq : la période est le seul
 *  réglage qui compte vraiment pour l'autonomie.
 *
 *  ─────────────────────────────────────────────────────────────────────────
 *  LIMITE CONNUE DU DS18B20, À LIRE AVANT DE L'INSTALLER DANS UN CONGÉLATEUR
 *
 *  Le DS18B20 est donné à ±0,5 °C entre −10 et +85 °C seulement. En dessous,
 *  la tolérance monte jusqu'à ±2 °C — insuffisant pour justifier un −18 °C
 *  devant un inspecteur. Deux parades, cumulables :
 *
 *    · le décalage de correction (DECALAGE, réglable depuis l'app), relevé
 *      une fois contre un thermomètre étalonné. C'est aussi la vérification
 *      périodique qu'exige la réglementation ;
 *    · pour du négatif, prévoir à terme une Pt1000, qui tient ±0,3 °C
 *      jusqu'à −50 °C.
 *
 *  Et dans tous les cas : la sonde se place dans un flacon de glycol, jamais
 *  à l'air libre. À l'air libre, chaque ouverture de porte déclenche une
 *  fausse alerte ; dans le glycol, on mesure la température du produit,
 *  qui est la seule qui intéresse la réglementation.
 *
 *  ─────────────────────────────────────────────────────────────────────────
 *  BIBLIOTHÈQUES :  OneWire · DallasTemperature  (gestionnaire Arduino)
 *  CARTE         :  ESP32 Dev Module
 */

#include <OneWire.h>
#include <DallasTemperature.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>
#include <WiFi.h>
#include <HTTPClient.h>
#include <Preferences.h>
#include <esp_sleep.h>

// ═════════════════════════════════════════════════════════════════════════
//  RÉGLAGES
// ═════════════════════════════════════════════════════════════════════════

static const uint8_t  BROCHE_SONDE      = 4;        // DS18B20 sur GPIO 4
static const uint8_t  BROCHE_BOUTON     = 0;        // BOOT : passe en appairage
static const uint8_t  BROCHE_BATTERIE   = 35;       // pont diviseur, 255 si absent

static const char*    NOM_SONDE         = "HACCP-C456";

// Le numéro de série distingue deux sondes du même modèle. À changer pour
// chaque exemplaire fabriqué — c'est lui que l'app retient à l'appairage.
static const uint32_t NUMERO_SERIE      = 0xC456;

static const uint16_t PERIODE_DEFAUT_MIN = 5;       // entre deux mesures
static const uint16_t PERIODE_WIFI_MIN   = 60;      // entre deux envois Wi-Fi
static const uint16_t FENETRE_BLE_MS     = 3000;    // diffusion par réveil
static const uint16_t FENETRE_ALERTE_MS  = 10000;   // diffusion quand ça va mal
static const uint16_t PERIODE_ALERTE_MIN = 1;       // mesure quand ça va mal
static const uint16_t FENETRE_APPAIRAGE_S = 120;    // après appui sur le bouton

static const uint16_t CAPACITE_TAMPON    = 288;     // 24 h à 5 min

// Diffusion : UUID 16 bits de service.
//
// iOS n'autorise le scan en arrière-plan QUE filtré sur un UUID de service.
// Sans cet UUID dans la trame d'annonce, l'app ne collecterait rien dès
// qu'elle n'est pas au premier plan — c'est-à-dire presque toujours.
//
// 0xFFE0 est un UUID de convenance. Avant commercialisation, il faut un
// identifiant attribué par le Bluetooth SIG.
static const uint16_t UUID_SERVICE_DIFFUSION = 0xFFE0;

// Configuration : service GATT 128 bits, joignable seulement en appairage.
#define UUID_SERVICE_CONFIG   "7f2c1a00-9b3e-4d51-8a16-0c5f7e2b4d90"
#define UUID_CARAC_REGLAGES   "7f2c1a01-9b3e-4d51-8a16-0c5f7e2b4d90"
#define UUID_CARAC_HISTORIQUE "7f2c1a02-9b3e-4d51-8a16-0c5f7e2b4d90"
#define UUID_CARAC_ETAT       "7f2c1a03-9b3e-4d51-8a16-0c5f7e2b4d90"

// ═════════════════════════════════════════════════════════════════════════
//  ÉTAT D'UNE MESURE
// ═════════════════════════════════════════════════════════════════════════

enum EtatMesure : uint8_t {
    MESURE_OK       = 0,   // valeur exploitable
    MESURE_SUSPECTE = 1,   // valeur gardée, mais variation anormale
    MESURE_PANNE    = 2    // capteur muet ou incohérent : pas de valeur
};

struct Enregistrement {
    uint32_t instant;      // secondes depuis le premier démarrage
    int16_t  centiemes;    // température ×100
    uint8_t  etat;
    uint8_t  reserve;
};

// ═════════════════════════════════════════════════════════════════════════
//  MÉMOIRE QUI SURVIT AU SOMMEIL PROFOND
//
//  Le sommeil profond est un redémarrage : seule la mémoire RTC (8 Ko)
//  traverse. Le tampon y tient en 2,3 Ko.
//
//  Une coupure d'alimentation, elle, efface tout : les réglages vont donc
//  en NVS (Preferences), qui est en flash.
// ═════════════════════════════════════════════════════════════════════════

RTC_DATA_ATTR uint32_t       horloge           = 0;   // secondes cumulées
RTC_DATA_ATTR uint32_t       sequence          = 0;   // mesures depuis la pose
RTC_DATA_ATTR uint32_t       dernierEnvoiWifi  = 0;
RTC_DATA_ATTR uint16_t       nbEnregistrements = 0;
RTC_DATA_ATTR uint16_t       tete              = 0;   // prochaine écriture
RTC_DATA_ATTR int16_t        dernierValide     = 0;
RTC_DATA_ATTR uint16_t       cyclesHorsPlage   = 0;   // depuis le début de l'écart
RTC_DATA_ATTR bool           aDejaMesure       = false;
RTC_DATA_ATTR Enregistrement tampon[CAPACITE_TAMPON];

// ═════════════════════════════════════════════════════════════════════════
//  OBJETS
// ═════════════════════════════════════════════════════════════════════════

OneWire            busUnFil(BROCHE_SONDE);
DallasTemperature  capteur(&busUnFil);
Preferences        reglages;

static uint16_t periodeMinutes = PERIODE_DEFAUT_MIN;
static int16_t  decalage       = 0;        // correction d'étalonnage, ×100

/*  Les seuils de l'enceinte, en centièmes de degré.
 *
 *  Ils sont posés par l'app à l'appairage, d'après le type d'enceinte :
 *  0 à +4 °C pour une banque réfrigérée, −24 à −18 pour un congélateur. La
 *  même sonde sert aux deux — c'est l'enceinte qui porte les limites, pas
 *  le capteur, et une sonde déplacée hérite des limites de son nouveau poste.
 *
 *  Pourquoi les mettre AUSSI dans la sonde, alors que l'app sait les juger ?
 *  Pour deux raisons que la radio impose :
 *
 *    · la sonde peut allonger sa diffusion et resserrer sa période quand ça
 *      va mal, pour que le téléphone l'entende plus tôt. Elle ne peut le
 *      décider que si elle connaît ses propres seuils ;
 *    · le drapeau « hors plage » voyage dans la trame d'annonce : l'app
 *      affiche l'alerte à la première trame reçue, sans rien calculer.
 *
 *  MAIS_SEUIL_ABSENT désactive la surveillance : une cellule de
 *  refroidissement est hors plage pendant tout son cycle, par construction.
 */
static const int16_t SEUIL_ABSENT = 32767;
static int16_t  seuilMin       = SEUIL_ABSENT;
static int16_t  seuilMax       = SEUIL_ABSENT;

/*  Minutes d'écart continu avant de confirmer l'alerte.
 *
 *  C'EST LE RÉGLAGE LE PLUS IMPORTANT DU FICHIER.
 *
 *  Une chambre froide sort de sa plage plusieurs fois par jour : dégivrage,
 *  livraison, service. Alerter dès la première mesure, c'est six fausses
 *  alertes quotidiennes — et un cuisinier qui coupe les notifications dans
 *  la semaine. La fonction est alors morte, et pire que morte : elle ne
 *  préviendra pas le jour où le compresseur lâchera vraiment.
 *
 *  Un dégivrage de congélateur dure vingt à trente minutes. Quarante-cinq
 *  minutes d'écart continu, ce n'est plus un dégivrage.
 */
static uint16_t minutesAvantAlerte = 30;
static String   ssid, motDePasse, urlServeur;

static bool appairageEnCours = false;
static bool clientConnecte   = false;

// ═════════════════════════════════════════════════════════════════════════
//  MESURE
// ═════════════════════════════════════════════════════════════════════════

/*  Les trois valeurs que le DS18B20 renvoie quand il va mal :
 *
 *    −127,00  aucun capteur sur le bus (fil coupé, soudure froide)
 *      85,00  valeur de réinitialisation : la conversion n'a pas abouti,
 *             presque toujours une alimentation insuffisante
 *       0,00  bus mal tiré au niveau haut
 *
 *  Les confondre avec de vraies températures, c'est écrire « 85 °C » dans
 *  le registre d'une chambre froide. On les rejette explicitement.
 */
static bool valeurPlausible(float c) {
    if (c <= DEVICE_DISCONNECTED_C + 1.0f) return false;   // −127
    if (fabsf(c - 85.0f) < 0.01f)          return false;   // réinitialisation
    if (fabsf(c)         < 0.0001f)        return false;   // zéro exact
    return (c > -55.0f && c < 125.0f);                     // plage du composant
}

/*  Trois conversions, on garde la médiane.
 *
 *  Une seule lecture suffit quand tout va bien ; la médiane élimine le coup
 *  isolé dû à un parasite sur le bus, fréquent avec un câble de plusieurs
 *  mètres dans une cuisine pleine de moteurs.
 *
 *  Résolution 11 bits (0,125 °C) et non 12 : la conversion dure 375 ms au
 *  lieu de 750. Sur trois lectures, c'est une seconde d'éveil économisée à
 *  chaque cycle, et la résolution n'est pas ce qui limite la précision —
 *  c'est la tolérance du composant.
 */
static EtatMesure mesurer(int16_t& centiemesSortie) {
    capteur.begin();
    capteur.setResolution(11);

    float lues[3];
    uint8_t bonnes = 0;

    for (uint8_t i = 0; i < 3; i++) {
        capteur.requestTemperatures();
        float c = capteur.getTempCByIndex(0);
        if (valeurPlausible(c)) lues[bonnes++] = c;
        delay(20);
    }

    if (bonnes == 0) return MESURE_PANNE;

    // Médiane (tri de trois éléments au plus : un tri à bulles suffit).
    for (uint8_t i = 0; i < bonnes; i++)
        for (uint8_t j = i + 1; j < bonnes; j++)
            if (lues[j] < lues[i]) { float t = lues[i]; lues[i] = lues[j]; lues[j] = t; }

    float retenue = lues[bonnes / 2];
    int16_t centiemes = (int16_t)lroundf(retenue * 100.0f) + decalage;

    /*  Variation anormale : on marque, on ne jette pas.
     *
     *  Dans un flacon de glycol, la température ne peut pas bouger de 5 °C
     *  en cinq minutes — l'inertie l'interdit. Une telle variation signale
     *  un capteur qui lâche, pas une chambre froide qui chauffe.
     *
     *  Mais écarter la valeur serait pire que la garder : un registre dont
     *  on efface ce qui dérange ne prouve plus rien. On la marque suspecte,
     *  l'app l'affiche autrement, et l'opérateur tranche.
     */
    EtatMesure etat = MESURE_OK;
    if (aDejaMesure) {
        float degresParMinute = fabsf(centiemes - dernierValide) / 100.0f
                              / (float)periodeMinutes;
        if (degresParMinute > 1.0f) etat = MESURE_SUSPECTE;
    }

    dernierValide = centiemes;
    aDejaMesure   = true;
    centiemesSortie = centiemes;
    return etat;
}

static uint8_t niveauBatterie() {
    if (BROCHE_BATTERIE == 255) return 0xFF;      // non câblée

    analogReadResolution(12);
    analogSetPinAttenuation(BROCHE_BATTERIE, ADC_11db);

    uint32_t somme = 0;
    for (uint8_t i = 0; i < 8; i++) { somme += analogRead(BROCHE_BATTERIE); delay(2); }

    // Pont diviseur 1:2, référence 3,3 V, cellule lithium 3,0–4,2 V.
    float tension = (somme / 8.0f) * (3.3f / 4095.0f) * 2.0f;
    float part    = (tension - 3.0f) / (4.2f - 3.0f);
    return (uint8_t)constrain(part * 100.0f, 0.0f, 100.0f);
}

// ═════════════════════════════════════════════════════════════════════════
//  SURVEILLANCE DES SEUILS
// ═════════════════════════════════════════════════════════════════════════

static bool surveillanceActive() {
    return seuilMin != SEUIL_ABSENT && seuilMax != SEUIL_ABSENT;
}

static bool horsPlage(int16_t centiemes) {
    if (!surveillanceActive()) return false;
    return centiemes < seuilMin || centiemes > seuilMax;
}

/// Vrai quand l'écart dure depuis assez longtemps pour ne plus être un
/// dégivrage ni une porte ouverte.
static bool alerteConfirmee() {
    if (!surveillanceActive() || cyclesHorsPlage == 0) return false;
    uint32_t minutes = (uint32_t)cyclesHorsPlage * periodeMinutes;
    return minutes >= minutesAvantAlerte;
}

/*  Quand ça va mal, la sonde se presse.
 *
 *  Elle mesure toutes les minutes au lieu de cinq et diffuse dix secondes au
 *  lieu de trois : le téléphone qui passe dans le couloir a bien plus de
 *  chances de l'entendre, et l'alerte arrive avec des minutes d'avance au
 *  lieu de dizaines. Le surcoût en énergie n'existe que pendant l'incident,
 *  c'est-à-dire quelques heures par an.
 */
static uint16_t periodeCourante() {
    return horsPlage(dernierValide) ? PERIODE_ALERTE_MIN : periodeMinutes;
}

// ═════════════════════════════════════════════════════════════════════════
//  TAMPON
// ═════════════════════════════════════════════════════════════════════════

static void enregistrer(int16_t centiemes, EtatMesure etat) {
    tampon[tete] = { horloge, centiemes, (uint8_t)etat, 0 };
    tete = (tete + 1) % CAPACITE_TAMPON;
    if (nbEnregistrements < CAPACITE_TAMPON) nbEnregistrements++;
    sequence++;
}

/// Parcourt le tampon du plus ancien au plus récent.
static const Enregistrement& enregistrementAt(uint16_t i) {
    uint16_t debut = (tete + CAPACITE_TAMPON - nbEnregistrements) % CAPACITE_TAMPON;
    return tampon[(debut + i) % CAPACITE_TAMPON];
}

// ═════════════════════════════════════════════════════════════════════════
//  DIFFUSION BLE
//
//  Trame d'annonce, 31 octets au maximum :
//
//      drapeaux                       3
//      données de service 0xFFE0     16   (1+1+2 + 12 utiles)
//      ──────────────────────────────────
//                                    19   — il reste de la marge
//
//  Le nom passe dans la réponse au scan, qui dispose de ses propres
//  31 octets. Le mettre dans l'annonce la ferait déborder.
//
//  Les douze octets utiles :
//
//      [0]      version du format
//      [1]      drapeaux : b0 appairage · b1 Wi-Fi réglé · b2 arriéré
//      [2..3]   température ×100, entier signé, gros-boutiste
//      [4..7]   numéro de séquence
//      [8..9]   enregistrements en mémoire
//      [10]     batterie en %, 0xFF si inconnue
//      [11]     état de la dernière mesure
// ═════════════════════════════════════════════════════════════════════════

static void diffuser(int16_t centiemes, EtatMesure etat, bool enAppairage) {
    BLEDevice::init(NOM_SONDE);

    uint8_t drapeaux = 0;
    if (enAppairage)            drapeaux |= 0x01;
    if (ssid.length() > 0)      drapeaux |= 0x02;
    if (nbEnregistrements)      drapeaux |= 0x04;
    if (horsPlage(centiemes))   drapeaux |= 0x08;   // écart en cours
    if (alerteConfirmee())      drapeaux |= 0x10;   // écart qui dure
    if (surveillanceActive())   drapeaux |= 0x20;   // seuils posés

    uint8_t p[12];
    p[0]  = 1;
    p[1]  = drapeaux;
    p[2]  = (uint8_t)((centiemes >> 8) & 0xFF);
    p[3]  = (uint8_t)( centiemes       & 0xFF);
    p[4]  = (uint8_t)((sequence >> 24) & 0xFF);
    p[5]  = (uint8_t)((sequence >> 16) & 0xFF);
    p[6]  = (uint8_t)((sequence >>  8) & 0xFF);
    p[7]  = (uint8_t)( sequence        & 0xFF);
    p[8]  = (uint8_t)((nbEnregistrements >> 8) & 0xFF);
    p[9]  = (uint8_t)( nbEnregistrements       & 0xFF);
    p[10] = niveauBatterie();
    p[11] = (uint8_t)etat;

    BLEAdvertisementData annonce;
    annonce.setFlags(0x06);                      // découvrable, BLE seul
    annonce.setServiceData(BLEUUID((uint16_t)UUID_SERVICE_DIFFUSION),
                           std::string((char*)p, sizeof(p)));

    BLEAdvertisementData reponse;
    reponse.setName(NOM_SONDE);

    BLEAdvertising* pub = BLEDevice::getAdvertising();
    pub->setAdvertisementData(annonce);
    pub->setScanResponseData(reponse);
    pub->setMinInterval(0x00A0);                 // 100 ms
    pub->setMaxInterval(0x00F0);                 // 150 ms
    pub->start();
}

// ═════════════════════════════════════════════════════════════════════════
//  SERVICE DE CONFIGURATION — seulement pendant la fenêtre d'appairage
//
//  Le mot de passe du Wi-Fi transite ici. La vraie barrière n'est pas
//  cryptographique, elle est physique : le service n'existe que deux minutes
//  après un appui sur le bouton de la sonde. Qui n'a pas la sonde en main
//  n'a rien à écrire.
// ═════════════════════════════════════════════════════════════════════════

class EcouteConnexion : public BLEServerCallbacks {
    void onConnect(BLEServer*) override    { clientConnecte = true;  }
    void onDisconnect(BLEServer*) override { clientConnecte = false; }
};

/*  Réglages reçus en TLV : [type][longueur][valeur…]
 *
 *      1  SSID                       5  URL du serveur
 *      2  mot de passe               6  vider le tampon
 *      3  période en minutes
 *      4  décalage ×100 (16 bits signés)
 */
class EcouteReglages : public BLECharacteristicCallbacks {
    void onWrite(BLECharacteristic* c) override {
        std::string v = c->getValue();
        const uint8_t* o = (const uint8_t*)v.data();
        size_t n = v.size(), i = 0;

        reglages.begin("sonde", false);

        while (i + 2 <= n) {
            uint8_t type = o[i], lg = o[i + 1];
            i += 2;
            if (i + lg > n) break;

            switch (type) {
                case 1: ssid = String((const char*)(o + i), lg);
                        reglages.putString("ssid", ssid); break;
                case 2: motDePasse = String((const char*)(o + i), lg);
                        reglages.putString("mdp", motDePasse); break;
                case 3: if (lg >= 2) {
                            periodeMinutes = (o[i] << 8) | o[i + 1];
                            periodeMinutes = constrain(periodeMinutes, 1, 240);
                            reglages.putUShort("periode", periodeMinutes);
                        } break;
                case 4: if (lg >= 2) {
                            decalage = (int16_t)((o[i] << 8) | o[i + 1]);
                            reglages.putShort("decalage", decalage);
                        } break;
                case 5: urlServeur = String((const char*)(o + i), lg);
                        reglages.putString("url", urlServeur); break;
                case 6: nbEnregistrements = 0; tete = 0; break;
                case 7: if (lg >= 2) {
                            seuilMin = (int16_t)((o[i] << 8) | o[i + 1]);
                            reglages.putShort("smin", seuilMin);
                        } break;
                case 8: if (lg >= 2) {
                            seuilMax = (int16_t)((o[i] << 8) | o[i + 1]);
                            reglages.putShort("smax", seuilMax);
                        } break;
                case 9: if (lg >= 2) {
                            minutesAvantAlerte = (o[i] << 8) | o[i + 1];
                            reglages.putUShort("grace", minutesAvantAlerte);
                        } break;
            }
            i += lg;
        }

        reglages.end();
    }
};

/*  L'historique part par paquets de vingt enregistrements, du plus ancien au
 *  plus récent, puis un paquet vide pour dire que c'est fini.
 *
 *  Chaque enregistrement, huit octets :
 *      [0..3] âge en secondes AU MOMENT DE L'ENVOI
 *      [4..5] température ×100
 *      [6]    état
 *      [7]    réservé
 *
 *  C'est bien un âge, pas une date : le téléphone fera « maintenant moins
 *  l'âge ». La sonde n'a aucune idée de l'heure qu'il est, et c'est voulu.
 */
static void envoyerHistorique(BLECharacteristic* carac) {
    const uint8_t PAR_PAQUET = 20;
    uint8_t paquet[PAR_PAQUET * 8];

    for (uint16_t debut = 0; debut < nbEnregistrements; debut += PAR_PAQUET) {
        uint8_t combien = min((uint16_t)PAR_PAQUET, (uint16_t)(nbEnregistrements - debut));

        for (uint8_t k = 0; k < combien; k++) {
            const Enregistrement& e = enregistrementAt(debut + k);
            uint32_t age = horloge - e.instant;
            uint8_t* d = paquet + k * 8;
            d[0] = (age >> 24) & 0xFF;  d[1] = (age >> 16) & 0xFF;
            d[2] = (age >>  8) & 0xFF;  d[3] =  age        & 0xFF;
            d[4] = (e.centiemes >> 8) & 0xFF;
            d[5] =  e.centiemes       & 0xFF;
            d[6] = e.etat;
            d[7] = 0;
        }

        carac->setValue(paquet, combien * 8);
        carac->notify();
        delay(30);                   // laisse le téléphone suivre
    }

    carac->setValue((uint8_t*)"", 0);   // fin de l'historique
    carac->notify();
}

static void ouvrirAppairage() {
    BLEDevice::init(NOM_SONDE);

    BLEServer* serveur = BLEDevice::createServer();
    serveur->setCallbacks(new EcouteConnexion());

    BLEService* service = serveur->createService(UUID_SERVICE_CONFIG);

    BLECharacteristic* cReglages = service->createCharacteristic(
        UUID_CARAC_REGLAGES, BLECharacteristic::PROPERTY_WRITE);
    cReglages->setCallbacks(new EcouteReglages());

    BLECharacteristic* cHistorique = service->createCharacteristic(
        UUID_CARAC_HISTORIQUE, BLECharacteristic::PROPERTY_NOTIFY);
    cHistorique->addDescriptor(new BLE2902());

    BLECharacteristic* cEtat = service->createCharacteristic(
        UUID_CARAC_ETAT, BLECharacteristic::PROPERTY_READ);

    // Identité et réglages courants, pour que l'app affiche l'existant.
    uint8_t etat[18];
    etat[0] = 1;
    etat[1] = (NUMERO_SERIE >> 24) & 0xFF;  etat[2] = (NUMERO_SERIE >> 16) & 0xFF;
    etat[3] = (NUMERO_SERIE >>  8) & 0xFF;  etat[4] =  NUMERO_SERIE        & 0xFF;
    etat[5] = (periodeMinutes >> 8) & 0xFF; etat[6] = periodeMinutes & 0xFF;
    etat[7] = (decalage >> 8) & 0xFF;       etat[8] = decalage & 0xFF;
    etat[9] = niveauBatterie();
    etat[10] = (nbEnregistrements >> 8) & 0xFF;
    etat[11] =  nbEnregistrements       & 0xFF;
    etat[12] = (seuilMin >> 8) & 0xFF;      etat[13] = seuilMin & 0xFF;
    etat[14] = (seuilMax >> 8) & 0xFF;      etat[15] = seuilMax & 0xFF;
    etat[16] = (minutesAvantAlerte >> 8) & 0xFF;
    etat[17] =  minutesAvantAlerte       & 0xFF;
    cEtat->setValue(etat, sizeof(etat));

    service->start();

    BLEAdvertisementData annonce;
    annonce.setFlags(0x06);
    annonce.setCompleteServices(BLEUUID(UUID_SERVICE_CONFIG));

    BLEAdvertisementData reponse;
    reponse.setName(NOM_SONDE);

    BLEAdvertising* pub = BLEDevice::getAdvertising();
    pub->setAdvertisementData(annonce);
    pub->setScanResponseData(reponse);
    pub->start();

    // Deux minutes d'attente, prolongées tant qu'un téléphone est connecté.
    uint32_t debut = millis();
    while (millis() - debut < FENETRE_APPAIRAGE_S * 1000UL || clientConnecte) {
        if (clientConnecte && nbEnregistrements) {
            envoyerHistorique(cHistorique);
            while (clientConnecte) delay(200);
        }
        delay(200);
    }
}

// ═════════════════════════════════════════════════════════════════════════
//  ENVOI WI-FI — une fois par heure, jamais à chaque mesure
// ═════════════════════════════════════════════════════════════════════════

static bool envoyerParWifi() {
    if (ssid.length() == 0 || urlServeur.length() == 0) return false;

    WiFi.mode(WIFI_STA);
    WiFi.begin(ssid.c_str(), motDePasse.c_str());

    uint32_t debut = millis();
    while (WiFi.status() != WL_CONNECTED) {
        if (millis() - debut > 12000) {            // chambre froide fermée
            WiFi.disconnect(true, true);
            WiFi.mode(WIFI_OFF);
            return false;
        }
        delay(200);
    }

    String corps = "{\"sonde\":\"" + String(NUMERO_SERIE, HEX) + "\",\"releves\":[";
    for (uint16_t i = 0; i < nbEnregistrements; i++) {
        const Enregistrement& e = enregistrementAt(i);
        if (i) corps += ",";
        corps += "{\"age\":" + String(horloge - e.instant)
              +  ",\"c\":"   + String(e.centiemes)
              +  ",\"e\":"   + String(e.etat) + "}";
    }
    corps += "],\"batterie\":" + String(niveauBatterie()) + "}";

    HTTPClient http;
    http.setTimeout(8000);
    http.begin(urlServeur);
    http.addHeader("Content-Type", "application/json");
    int code = http.POST(corps);
    http.end();

    WiFi.disconnect(true, true);
    WiFi.mode(WIFI_OFF);

    // Le tampon n'est vidé que sur un accusé franc. Un doute, et on garde :
    // une mesure envoyée deux fois se dédoublonne, une mesure perdue, non.
    if (code >= 200 && code < 300) {
        nbEnregistrements = 0;
        tete = 0;
        return true;
    }
    return false;
}

// ═════════════════════════════════════════════════════════════════════════
//  CYCLE
// ═════════════════════════════════════════════════════════════════════════

static void dormir(uint32_t secondes) {
    horloge += (millis() / 1000) + secondes;
    esp_sleep_enable_timer_wakeup((uint64_t)secondes * 1000000ULL);
    esp_sleep_enable_ext0_wakeup((gpio_num_t)BROCHE_BOUTON, 0);   // bouton
    esp_deep_sleep_start();
}

void setup() {
    pinMode(BROCHE_BOUTON, INPUT_PULLUP);

    reglages.begin("sonde", true);
    ssid           = reglages.getString("ssid", "");
    motDePasse     = reglages.getString("mdp", "");
    urlServeur     = reglages.getString("url", "");
    periodeMinutes = reglages.getUShort("periode", PERIODE_DEFAUT_MIN);
    decalage       = reglages.getShort("decalage", 0);
    seuilMin       = reglages.getShort("smin", SEUIL_ABSENT);
    seuilMax       = reglages.getShort("smax", SEUIL_ABSENT);
    minutesAvantAlerte = reglages.getUShort("grace", 30);
    reglages.end();

    bool parBouton = (esp_sleep_get_wakeup_cause() == ESP_SLEEP_WAKEUP_EXT0);

    int16_t centiemes = dernierValide;
    EtatMesure etat = mesurer(centiemes);
    if (etat != MESURE_PANNE) {
        // Le compteur d'écart : il monte tant qu'on est dehors, il retombe
        // d'un coup dès qu'on rentre. Un aller-retour ne confirme rien.
        if (horsPlage(centiemes)) cyclesHorsPlage++;
        else                      cyclesHorsPlage = 0;

        enregistrer(centiemes, etat);
    } else {
        // Une panne s'inscrit aussi : un trou inexpliqué dans un registre
        // est plus difficile à défendre qu'une panne datée.
        enregistrer(0, MESURE_PANNE);
    }

    if (parBouton) {
        ouvrirAppairage();
    } else {
        if (horloge - dernierEnvoiWifi >= PERIODE_WIFI_MIN * 60UL) {
            if (envoyerParWifi()) dernierEnvoiWifi = horloge;
        }
        diffuser(centiemes, etat, false);
        delay(alerteConfirmee() ? FENETRE_ALERTE_MS : FENETRE_BLE_MS);
    }

    dormir(periodeCourante() * 60UL);
}

void loop() { }   // jamais atteint : chaque cycle finit en sommeil profond
