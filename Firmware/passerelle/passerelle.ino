/* passerelle.ino — le ramasseur permanent de HACCP Pocket.
 *
 * Carte   : ESP32 classique (DevKit, WROOM-32), branchée au secteur.
 * Rôle    : écouter toutes les sondes en Bluetooth, vider leur mémoire,
 *           et pousser les relevés vers le relais en Wi-Fi.
 *
 * Protocole des sondes : ../../Docs/PROTOCOLE-BLE-v2.md
 *
 * ─────────────────────────────────────────────────────────────────────────
 * POURQUOI CETTE BOÎTE EXISTE
 * ─────────────────────────────────────────────────────────────────────────
 *
 * Le téléphone du cuisinier était le ramasseur. C'était une erreur : il
 * quitte le bâtiment le soir, on le ferme d'un geste, et iOS décide seul
 * quand lui laisser la radio. Un registre qui ne se remplit que « si
 * quelqu'un passe à portée » n'est pas un registre automatique.
 *
 * Cette carte, elle, ne bouge pas et ne dort jamais. Le registre se remplit
 * la nuit, le dimanche, pendant les vacances. L'application devient un
 * lecteur : elle affiche ce que le serveur sait déjà.
 *
 * ─────────────────────────────────────────────────────────────────────────
 * LA CHAÎNE DE GARDE
 * ─────────────────────────────────────────────────────────────────────────
 *
 * Une sonde garde ses relevés jusqu'à l'acquittement. Cette passerelle
 * n'acquitte qu'après un 2xx du serveur, et le serveur ne répond 2xx
 * qu'une fois sa transaction écrite.
 *
 * ORDRE À NE JAMAIS INVERSER : lire, envoyer, ATTENDRE LA RÉPONSE,
 * acquitter. Acquitter avant d'avoir la réponse, c'est effacer dans la
 * sonde des relevés que personne n'a reçus — et un trou dans un registre
 * réglementaire ne se rattrape pas.
 *
 * Couper le courant n'importe où dans cette séquence ne perd rien : au pire
 * un lot part deux fois, et le serveur écarte le doublon.
 *
 * ─────────────────────────────────────────────────────────────────────────
 * L'HEURE
 * ─────────────────────────────────────────────────────────────────────────
 *
 * Les sondes ne savent pas quel jour on est : elles comptent les secondes
 * depuis leur mise sous tension. La passerelle, elle, a le réseau et donc
 * l'heure NTP. Elle date chaque relevé par soustraction :
 *
 *     date = maintenant − (tics de la sonde maintenant − tics du relevé)
 *
 * Aucune dérive ne s'accumule, et il n'y a aucune horloge à régler dans les
 * sondes.
 */

#include "config.h"

/*  Dérive d'horloge tolérée avant remise à l'heure, en secondes.
 *
 *  Défini ici avec une valeur par défaut : un config.h antérieur à ce
 *  correctif compile sans modification. Pour changer la valeur, la
 *  définir dans config.h — celle-ci ne s'appliquera plus. */
#ifndef DERIVE_TOLEREE_S
  #define DERIVE_TOLEREE_S 60
#endif

/*  Vérifier un certificat sur une adresse en http:// n'a aucun sens, et
 *  l'erreur est silencieuse : le réglage dit « chiffré », le trafic part
 *  en clair. Autant la faire échouer à la compilation.
 *
 *  Le test porte sur le cinquième caractère : 's' dans "https:", ':' dans
 *  "http:". Un littéral de chaîne est une constante, static_assert sait
 *  donc le lire. */
#if VERIFIER_CERTIFICAT
  static_assert(SERVEUR_URL[4] == 's',
                "VERIFIER_CERTIFICAT exige une adresse https:// dans SERVEUR_URL");
#endif
#include <esp_system.h>
#include <esp_task_wdt.h>
#include <esp_log.h>
#include <ArduinoOTA.h>

/*  Réglages OTA, avec des valeurs de repli pour ne pas casser un config.h
 *  existant. Mettez votre propre mot de passe dans config.h :
 *
 *      #define MDP_OTA "ce-que-vous-voulez"
 */
#ifndef NOM_OTA
  #define NOM_OTA NOM_PASSERELLE
#endif
#ifndef MDP_OTA
  #define MDP_OTA "haccp-a-changer"
#endif

#include <WiFi.h>
#include <HTTPClient.h>
#include <WiFiClientSecure.h>
#include <time.h>

#include <BLEDevice.h>
#include <BLEUtils.h>
#include <BLEScan.h>
#include <BLEAdvertisedDevice.h>
#include <BLEClient.h>

/* ============ Protocole des sondes ============ */

static BLEUUID UUID_SERVICE   ("e9ea0001-6d2c-4f8b-9a35-0b7c1d4e5f60");
static BLEUUID UUID_ETAT      ("e9ea0002-6d2c-4f8b-9a35-0b7c1d4e5f60");
static BLEUUID UUID_HISTORIQUE("e9ea0003-6d2c-4f8b-9a35-0b7c1d4e5f60");
static BLEUUID UUID_COMMANDE  ("e9ea0004-6d2c-4f8b-9a35-0b7c1d4e5f60");

#define TEMPERATURE_INVALIDE ((int16_t)0x8000)
#define HUMIDITE_INVALIDE    ((uint16_t)0xFFFF)

#define MAX_RELEVES 160          /* par connexion ; au-delà, tour suivant */

/*  L'API de balayage a changé entre les cœurs Arduino 2.x et 3.x, et pas
 *  de façon cohérente : selon la version, `getResults()` rend un pointeur
 *  là où `getDevice()` rend encore une valeur.
 *
 *  Plutôt que de parier sur un numéro de version — ce que j'ai fait, et qui
 *  n'a pas compilé — on laisse le compilateur choisir. Deux surcharges, et
 *  les deux formes passent.
 */
#if defined(ESP_ARDUINO_VERSION_MAJOR) && ESP_ARDUINO_VERSION_MAJOR >= 3
  #define RESULTATS_DU_SCAN(scan)   (*(scan)->getResults())
#else
  #define RESULTATS_DU_SCAN(scan)   ((scan)->getResults())
#endif

/*  Déclarations anticipées.
 *
 *  L'IDE Arduino fabrique tout seul les prototypes des fonctions du
 *  croquis et les colle juste avant la première fonction du fichier. Si
 *  une fonction prend un `const SondeVue&` et que la structure est
 *  définie plus bas, le prototype arrive avant elle : « does not name a
 *  type ». Nommer les structures ici suffit — une référence n'a pas
 *  besoin du détail de la structure, seulement de son nom.
 */
struct Releve;
struct SondeVue;

#if TRACE
  #define trace(...) do { Serial.printf(__VA_ARGS__); Serial.println(); } while (0)
#else
  #define trace(...) do {} while (0)
#endif

/* Octet 1 de l'état : la sonde sait quelle heure il est. */
#define DRAPEAU_HORLOGE_OK 0x01

/* ============ Ce qu'on ramasse ============ */

struct Releve {
  uint32_t tics;
  int16_t  centi;
  uint16_t humidite;
  uint8_t  pile;
  uint8_t  drapeaux;
  bool     avecHumidite;
};

/*  Ce qu'on retient d'un balayage : une adresse et un nom, rien de plus.
 *
 *  Pas de `BLEAdvertisedDevice` conservé : cet objet appartient à la pile
 *  BLE, sa durée de vie change d'une version du cœur à l'autre, et on se
 *  reconnecte très bien par adresse.
 */
#define MAX_SONDES 8

struct SondeVue {
  /*  Un pointeur, et non un `BLEAddress` directement : selon la version du
   *  cœur, cette classe n'a pas de constructeur par défaut, et un tableau
   *  statique en exigerait un. Le constructeur de copie, lui, existe
   *  partout. */
  BLEAddress* adresse;
  /*  Le type d'adresse voyage avec l'annonce, et il faut le rendre tel
   *  quel. Une sonde qui s'annonce en adresse aléatoire statique et qu'on
   *  rappelle en « publique » ne répond pas : la pile cherche un appareil
   *  qui n'existe pas, et rend « connexion refusée » sans plus. */
  esp_ble_addr_type_t typeAdresse;
  char        nom[20];
  uint16_t    attente;
};

static SondeVue trouvees[MAX_SONDES];
static uint8_t  nbTrouvees = 0;

/* Le déversement en cours. Variables globales parce que la notification
   BLE arrive dans un rappel qui ne peut rien rendre. */
/*  Un seul client, créé au démarrage et réutilisé.
 *
 *  `BLEDevice::deleteClient()` a disparu entre les versions du cœur, et un
 *  `delete` direct passerait à côté de la table interne que la pile BLE
 *  tient. Plutôt que de chercher la bonne incantation : on n'en crée
 *  qu'un, on le connecte et on le déconnecte. Rien à détruire, rien à
 *  fuir.
 */
static BLEClient* clientBLE = nullptr;

static Releve  tampon[MAX_RELEVES];
static uint16_t nbRecus = 0;
static uint16_t premierIndex = 0;
static bool     deversementFini = false;

/*  Les deux formes de `getResults()` selon la version du cœur.
 *
 *  Définies ici, et non plus haut : la première fonction du fichier est
 *  le point où l'IDE insère ses prototypes, et on le veut après les
 *  structures.
 */
static inline BLEAdvertisedDevice versDevice(BLEAdvertisedDevice  d) { return d; }
static inline BLEAdvertisedDevice versDevice(BLEAdvertisedDevice* d) { return *d; }

/* ============ Petit-boutiste ============ */

static uint16_t lireU16(const uint8_t* p) { return (uint16_t)p[0] | ((uint16_t)p[1] << 8); }
static uint32_t lireU32(const uint8_t* p) {
  return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

/* ============ Balayage ============ */

/*  Parcourt ce que le balayage a vu et retient les sondes qui ont quelque
 *  chose à donner.
 *
 *  Une sonde dont le compteur d'attente est à zéro est ignorée : la
 *  réveiller pour rien coûte plus cher, en énergie de SA batterie, que
 *  tout le reste de son cycle.
 */
static void oublierSondes() {
  for (uint8_t i = 0; i < nbTrouvees; i++) {
    delete trouvees[i].adresse;
    trouvees[i].adresse = nullptr;
  }
  nbTrouvees = 0;
}

static uint8_t sondesVues    = 0;   /* sondes HACCP reconnues au dernier tour,
                                       y compris celles qui n'ont rien à donner */
static int     appareilsVus  = 0;   /* tout ce que la radio a entendu, HACCP ou non */

/* ============ Sondes declarees ============

   La passerelle accrochait jusqu'ici n'importe quel appareil annoncant le
   bon service. Deux consequences, l'une agacante et l'autre grave :

     - les cartes d'essai alentour lui faisaient perdre trois tentatives de
       connexion par cycle, pour rien ;
     - n'importe qui pouvait poser une fausse sonde a portee et injecter des
       temperatures dans un registre reglementaire.

   SONDES_DECLAREES liste les suffixes des sondes de l'installation, separes
   par des virgules — « C456,E193 » pour HACCP-C456 et HACCP-E193. Tout le
   reste est ignore sans meme tenter la connexion.

   Une chaine vide accepte tout : c'est le reglage de l'etabli, jamais celui
   d'un client. */

static bool sondeDeclaree(const char* nom) {
  static const char liste[] = SONDES_DECLAREES;

  if (liste[0] == '\0') return true;      /* etabli : on accepte tout */
  if (!nom || !*nom)     return false;

  /* On ne compare que ce qui suit « HACCP- », pour que la liste reste
     lisible dans config.h. Un nom qui ne commence pas ainsi n'est pas
     des notres. */
  if (strncmp(nom, "HACCP-", 6) != 0) return false;
  const char* suffixe = nom + 6;
  size_t n = strlen(suffixe);

  for (const char* p = liste; *p; ) {
    while (*p == ' ' || *p == ',') p++;   /* virgules et espaces en trop */
    const char* debut = p;
    while (*p && *p != ',') p++;
    size_t len = p - debut;
    while (len && debut[len - 1] == ' ') len--;   /* espace avant la virgule */

    if (len == n && strncasecmp(debut, suffixe, n) == 0) return true;
  }
  return false;
}

/* ============ Chien de garde ============

   La passerelle est morte dans la nuit du 22 au 23 decembre, sans aucune
   explication : plus un relevé après une heure et quart, plus de reponse au
   ping, et au matin plus rien dans le journal. Branchee au secteur, elle
   n'est pas censee s'arreter.

   Le demarrage sait deja dire « chien de garde » — il ne manquait que le
   chien. Si la boucle principale ne donne plus signe de vie pendant ce
   delai, la puce redemarre d'elle-meme, se reconnecte et reprend son
   travail. Les releves, eux, attendent dans la sonde : rien n'est perdu, le
   tour suivant les prendra.

   Le delai doit couvrir la plus longue operation legitime d'un tour :
   balayage, connexion Wi-Fi, envoi HTTP, et surtout un transfert OTA, qui
   dure deux bonnes minutes. Toutes les attentes longues caressent le chien,
   celle de l'OTA comprise — c'est ce qui permet un delai aussi court que
   deux minutes sans jamais couper une mise a jour en cours. */
#define CHIEN_DE_GARDE_S 120

static void armerChienDeGarde() {
  /* Le coeur Arduino arme deja le chien de garde : init() refuse alors, et la
     pile ESP-IDF l'ecrit en rouge juste avant la premiere ligne utile —
     « TWDT already initialized ». Ce n'est pas une panne, c'est le chemin
     normal ; mais une ligne rouge au demarrage fait chercher un probleme la
     ou il n'y en a pas. On tait cette etiquette-la, le temps de la bascule. */
  esp_log_level_set("task_wdt", ESP_LOG_NONE);

  esp_task_wdt_config_t reglage = {
    .timeout_ms     = CHIEN_DE_GARDE_S * 1000,
    .idle_core_mask = 0,
    .trigger_panic  = true,
  };
  if (esp_task_wdt_init(&reglage) == ESP_ERR_INVALID_STATE)
    esp_task_wdt_reconfigure(&reglage);
  esp_task_wdt_add(NULL);

  esp_log_level_set("task_wdt", ESP_LOG_WARN);
}

static inline void caresser() {
  esp_task_wdt_reset();
}

static void retenirSondes(BLEScan* scan) {
  oublierSondes();
  sondesVues = 0;
  auto resultats = RESULTATS_DU_SCAN(scan);
  int total = resultats.getCount();
  appareilsVus = total;

  for (int i = 0; i < total && nbTrouvees < MAX_SONDES; i++) {
    BLEAdvertisedDevice device = versDevice(resultats.getDevice(i));

    /*  Un appareil qui s'appelle HACCP-… et qu'on écarte quand même, c'est
     *  exactement le cas qu'il faut voir passer. Sans cette trace, « aucune
     *  sonde entendue » couvre aussi bien une sonde éteinte qu'une sonde
     *  bien présente que le filtre rejette — et on cherche dans le noir.
     */
    auto nomBrut = device.getName();
    bool ressemble = (nomBrut.length() >= 5 &&
                      strncmp(nomBrut.c_str(), "HACCP", 5) == 0);

    if (!device.haveServiceUUID()) {
      if (ressemble) trace("  %s écarté : aucun UUID de service annoncé", nomBrut.c_str());
      continue;
    }
    if (!device.isAdvertisingService(UUID_SERVICE)) {
      if (ressemble) trace("  %s écarté : UUID de service inattendu (%s)",
                           nomBrut.c_str(), device.getServiceUUID().toString().c_str());
      continue;
    }
    if (!device.haveManufacturerData()) {
      if (ressemble) trace("  %s écarté : pas de données constructeur "
                           "(balayage passif ? réponse au scan perdue ?)", nomBrut.c_str());
      continue;
    }

    auto brut = device.getManufacturerData();
    if (brut.length() < 9) {
      if (ressemble) trace("  %s écarté : %u octets constructeur, 9 attendus",
                           nomBrut.c_str(), (unsigned)brut.length());
      continue;
    }
    const uint8_t* d = (const uint8_t*)brut.c_str();
    if (d[0] != 0xFF || d[1] != 0xFF) {
      if (ressemble) trace("  %s écarté : identifiant fabricant %02X%02X, FFFF attendu",
                           nomBrut.c_str(), d[1], d[0]);
      continue;
    }

    /* Le filtre vient ici, et non plus haut : une sonde ecartee a ce stade
       a deja passe les quatre criteres, donc c'est bien une sonde HACCP —
       simplement pas une des notres. Le dire franchement evite de chercher
       une panne la ou il n'y a qu'une declaration oubliee. */
    if (!sondeDeclaree(nomBrut.c_str())) {
      trace("  sonde inconnue ignoree : %s (absente de SONDES_DECLAREES)",
            nomBrut.length() ? nomBrut.c_str() : "sans nom");
      continue;
    }

    sondesVues++;

    uint16_t attente = lireU16(d + 6);
    if (attente == 0) continue;

    SondeVue& vue = trouvees[nbTrouvees++];
    vue.adresse = new BLEAddress(device.getAddress());
    /*  Conversion explicite : selon la version du cœur, getAddressType()
     *  rend soit l'énumération, soit l'octet brut. La conversion vaut
     *  dans les deux sens, la valeur est la même. */
    vue.typeAdresse = (esp_ble_addr_type_t)device.getAddressType();
    vue.attente = attente;

    auto nom = device.getName();
    if (nom.length() == 0) {
      snprintf(vue.nom, sizeof(vue.nom), "%s", vue.adresse->toString().c_str());
    } else {
      snprintf(vue.nom, sizeof(vue.nom), "%s", nom.c_str());
    }

    /*  La puissance du signal, parce qu'entendre n'est pas pouvoir parler.
     *  Une annonce est courte et répétée : elle passe encore à −95 dBm.
     *  Une connexion demande un échange dans les deux sens, et au-delà de
     *  −85 dBm elle échoue sans rien dire d'autre que « refusée ». */
    trace("vue %s, %u relevés en attente, %d dBm",
          vue.nom, (unsigned)attente, device.getRSSI());
  }

  /*  Rien du tout : on montre ce que la radio a entendu. Un appareil qui
   *  porte un nom est identifiable à l'œil ; s'il n'y a que des anonymes,
   *  c'est que la sonde n'émet pas. */
  if (sondesVues == 0 && total > 0) {
    for (int i = 0; i < total; i++) {
      BLEAdvertisedDevice device = versDevice(resultats.getDevice(i));
      auto nom = device.getName();
      if (nom.length() == 0) continue;
      trace("  entendu : %-20s %4d dBm", nom.c_str(), device.getRSSI());
    }
  }
}

/* ============ Notification d'historique ============ */

static void surHistorique(BLERemoteCharacteristic*, uint8_t* donnees,
                          size_t longueur, bool) {
  if (longueur < 4) return;

  uint16_t debut = lireU16(donnees);
  uint16_t combien = lireU16(donnees + 2);

  if (combien == 0) {                    /* paquet vide : c'est fini */
    deversementFini = true;
    return;
  }

  /* Le pas se déduit du paquet : 8 octets sans humidité, 10 avec. La
     passerelle n'a donc rien à savoir de la version de la sonde. */
  uint8_t pas = (uint8_t)((longueur - 4) / combien);
  if (pas < 8) return;

  if (nbRecus == 0) premierIndex = debut;

  for (uint16_t k = 0; k < combien && nbRecus < MAX_RELEVES; k++) {
    const uint8_t* c = donnees + 4 + k * pas;
    Releve& r = tampon[nbRecus++];
    r.tics         = lireU32(c);
    r.centi        = (int16_t)lireU16(c + 4);
    r.pile         = c[6];
    r.drapeaux     = c[7];
    r.avecHumidite = (pas >= 10);
    r.humidite     = r.avecHumidite ? lireU16(c + 8) : HUMIDITE_INVALIDE;
  }
}

/* ============ Envoi au relais ============ */

/* Rend le code HTTP, ou 0 si la requête n'a pas abouti.
   Zéro n'est pas un échec du serveur : c'est un échec du réseau, et dans
   les deux cas on n'acquitte pas. */
/*  Lit un entier dans la réponse du serveur, sans bibliothèque JSON.
 *
 *  La réponse tient en trente octets — {"ecrits":12,"refuses":0} — et
 *  embarquer un analyseur complet pour ça coûterait plus de flash que
 *  tout le reste du fichier. On cherche la clé, on saute le deux-points,
 *  on lit les chiffres.
 *
 *  Rend `defaut` si la clé est absente : c'est le cas d'un serveur plus
 *  ancien que ce correctif, et l'appelant doit pouvoir le distinguer
 *  d'un zéro franc.
 */
/*  La réponse est-elle ARRIVÉE EN ENTIER ?
 *
 *  `http.getString()` rend ce qui est arrivé, pas ce que le serveur a
 *  voulu dire. Une connexion coupée en route, un mandataire qui tronque,
 *  un serveur tué au milieu de sa phrase : on reçoit un morceau, et un
 *  morceau se lit aussi bien qu'un tout.
 *
 *  On exige donc un objet JSON complet : il commence par `{`, il finit
 *  par `}`, et les deux clés attendues y sont. Faute de quoi on ne sait
 *  pas ce que le serveur a décidé — et ne pas savoir, c'est ne pas
 *  acquitter.
 *
 *  Ce n'est pas une validation JSON complète, et ça n'a pas à l'être :
 *  le seul émetteur est notre propre serveur. Ce qu'on cherche à voir,
 *  c'est une phrase coupée, pas une phrase malveillante.
 */
static bool reponseEntiere(const String& corps) {
  int debut = 0;
  int fin = (int)corps.length() - 1;
  while (debut <= fin && isspace((unsigned char)corps[debut])) debut++;
  while (fin >= debut && isspace((unsigned char)corps[fin]))   fin--;
  if (fin <= debut) return false;
  if (corps[debut] != '{' || corps[fin] != '}') return false;
  return corps.indexOf("\"refuses\"") >= 0 && corps.indexOf("\"ecrits\"") >= 0;
}

static long lireEntierJson(const String& corps, const char* cle, long defaut) {
  String motif = String("\"") + cle + "\"";
  int i = corps.indexOf(motif);
  if (i < 0) return defaut;

  i += motif.length();
  while (i < (int)corps.length() && (corps[i] == ' ' || corps[i] == ':')) i++;

  bool negatif = (i < (int)corps.length() && corps[i] == '-');
  if (negatif) i++;

  if (i >= (int)corps.length() || !isdigit(corps[i])) return defaut;

  long valeur = 0;
  while (i < (int)corps.length() && isdigit(corps[i])) {
    valeur = valeur * 10 + (corps[i] - '0');
    i++;
  }
  return negatif ? -valeur : valeur;
}

/*  `refuses` ressort par le paramètre : le nombre de relevés que le
 *  serveur a refusé d'écrire, et qu'il refusera toujours. -1 veut dire
 *  « le serveur ne l'a pas dit ». */
static int pousser(const char* nomSonde, uint32_t ticsCourants,
                   uint32_t reference, uint16_t combien, time_t maintenant,
                   long* refuses) {
  if (refuses) *refuses = -1;
  String corps;
  corps.reserve(128 + combien * 110);
  corps  = "{\"passerelle\":\"" NOM_PASSERELLE "\",\"sondes\":[{\"sonde\":\"";
  corps += nomSonde;
  corps += "\",\"releves\":[";

  for (uint16_t i = 0; i < combien; i++) {
    const Releve& r = tampon[i];

    /*  La date du relevé, par soustraction — et il faut dire pourquoi.
     *
     *  La sonde ne date pas ses mesures. Son tampon ne contient que des
     *  secondes cumulées depuis son premier démarrage. La seule façon
     *  d'en tirer une date est de mesurer l'âge du relevé — l'écart entre
     *  son compteur et le compteur courant — et de le retrancher à
     *  l'heure connue de la passerelle.
     *
     *  Ce qui compte alors, c'est que `ticsCourants` et `maintenant`
     *  soient relevés au MÊME instant : tout délai entre les deux se
     *  reporte identiquement sur chaque date, et le même relevé déversé
     *  deux fois en ressort avec deux dates différentes — donc deux
     *  lignes au registre pour une seule mesure.
     *
     *  La « référence » que porte l'état ne sert pas ici : elle dit quelle
     *  heure il était quand on l'a réglée, pas à quelle heure le compteur
     *  valait zéro. L'ajouter aux tics revenait à compter deux fois le
     *  temps de fonctionnement.
     *
     *  Borné à zéro : les tics d'un relevé peuvent dépasser le compteur
     *  courant après un redémarrage de la sonde. Mieux vaut une date au
     *  présent qu'un relevé daté dans le futur.
     */
    time_t quand;
    if (reference != 0) {
      /*  La bonne méthode : la sonde connaît l'heure de son tic zéro,
       *  donc chaque relevé vaut `référence + ses tics`. Cette date est
       *  décidée à la mesure et ne bouge plus jamais — y compris pour un
       *  relevé déversé trois jours plus tard, après une panne réseau. */
      quand = (time_t)reference + (time_t)r.tics;
    } else {
      /*  Le pis-aller, tant que l'horloge n'est pas réglée : l'âge du
       *  relevé retranché à l'heure de la passerelle. Borné à zéro, car
       *  les tics peuvent dépasser le compteur courant après un
       *  redémarrage de la sonde — mieux vaut dater au présent que dans
       *  le futur. */
      uint32_t age = (ticsCourants > r.tics) ? (ticsCourants - r.tics) : 0;
      quand = maintenant - (time_t)age;
    }

    char iso[25];
    struct tm utc;
    gmtime_r(&quand, &utc);
    strftime(iso, sizeof(iso), "%Y-%m-%dT%H:%M:%SZ", &utc);

    if (i) corps += ",";
    corps += "{\"mesure_a\":\"";
    corps += iso;
    corps += "\",\"centi\":";
    /* `null` et jamais 0 : zéro degré est une température parfaitement
       plausible dans une chambre froide. */
    if (r.centi == TEMPERATURE_INVALIDE) corps += "null";
    else                                 corps += String(r.centi);
    corps += ",\"humidite\":";
    if (!r.avecHumidite || r.humidite == HUMIDITE_INVALIDE) corps += "null";
    else                                                    corps += String(r.humidite);
    corps += ",\"pile\":";
    corps += String(r.pile);
    corps += ",\"drapeaux\":";
    corps += String(r.drapeaux);
    corps += "}";
  }
  corps += "]}]}";

  HTTPClient http;
  bool ouvert;

#if VERIFIER_CERTIFICAT
  WiFiClientSecure clientTls;
  clientTls.setCACert(CERTIFICAT_RACINE);
  ouvert = http.begin(clientTls, SERVEUR_URL);
#else
  /*  setInsecure() accepte n'importe quel certificat, y compris celui d'un
   *  intrus qui se ferait passer pour le serveur. Acceptable sur l'établi,
   *  jamais chez un client. Le démarrage le dit à voix haute. */
  static WiFiClientSecure clientLache;
  clientLache.setInsecure();
  ouvert = (String(SERVEUR_URL).startsWith("https"))
         ? http.begin(clientLache, SERVEUR_URL)
         : http.begin(SERVEUR_URL);
#endif

  if (!ouvert) { trace("  ouverture HTTP impossible"); return 0; }

  http.setConnectTimeout(8000);
  http.setTimeout(12000);
  http.addHeader("Content-Type", "application/json");
  http.addHeader("Authorization", "Bearer " SERVEUR_JETON);

  int code = http.POST(corps);
  if (code <= 0) {
    trace("  envoi échoué : %s", http.errorToString(code).c_str());
  } else if (refuses) {
    /*  Le corps se lit AVANT http.end() : après, la connexion est rendue
     *  et la réponse perdue. */
    String reponse = http.getString();

    /*  On ne lit les nombres que si la phrase est entière. Sinon
     *  `refuses` reste à -1, et la porte d'acquittement refusera. */
    if (!reponseEntiere(reponse)) {
      trace("  réponse incomplète (%u octets) : rien ne sera acquitté",
            (unsigned)reponse.length());
    } else {
      *refuses = lireEntierJson(reponse, "refuses", -1);
      long ecrits = lireEntierJson(reponse, "ecrits", -1);
      trace("  serveur : %ld écrits, %ld refusés", ecrits, *refuses);
    }
  }
  http.end();
  return code;
}

/* ============ Une sonde, du début à la fin ============ */

static void traiter(const SondeVue& vue) {
  trace("→ %s", vue.nom);

  nbRecus = 0;
  premierIndex = 0;
  deversementFini = false;

  /*  Trois tentatives, pas une.
   *
   *  Une sonde sur pile n'écoute pas en permanence : entre le moment où
   *  son annonce est entendue et celui où on la rappelle, elle a pu
   *  refermer sa fenêtre. Et une sonde ESP32 n'accepte qu'un seul
   *  correspondant : si un téléphone tient encore le lien, le premier
   *  essai échoue et le suivant passe dès qu'il lâche.
   */
  bool relie = false;
  for (uint8_t essai = 1; essai <= 3 && !relie; essai++) {
    relie = clientBLE->connect(*vue.adresse, vue.typeAdresse);
    if (!relie) {
      trace("  connexion refusée (essai %u/3)", essai);
      clientBLE->disconnect();     /* nettoie un lien à moitié ouvert */
      delay(600);
    }
  }
  if (!relie) {
    trace("  abandon : la sonde n'accepte pas le lien");
    trace("  (un téléphone connecté dessus ? coupez son Bluetooth)");
    return;
  }

  BLERemoteService* service = clientBLE->getService(UUID_SERVICE);
  if (!service) { trace("  service absent"); clientBLE->disconnect(); return; }

  BLERemoteCharacteristic* cEtat      = service->getCharacteristic(UUID_ETAT);
  BLERemoteCharacteristic* cHisto     = service->getCharacteristic(UUID_HISTORIQUE);
  BLERemoteCharacteristic* cCommande  = service->getCharacteristic(UUID_COMMANDE);
  if (!cEtat || !cHisto || !cCommande) {
    trace("  caractéristiques incomplètes");
    clientBLE->disconnect(); return;
  }

  /* L'état d'abord : il porte les tics courants, sans lesquels aucun
     relevé ne peut être daté. */
  auto etat = cEtat->readValue();
  if (etat.length() < 20) {
    trace("  état illisible");
    clientBLE->disconnect(); return;
  }
  const uint8_t* e = (const uint8_t*)etat.c_str();
  uint8_t  drapeaux     = e[1];
  uint16_t attente      = lireU16(e + 8);
  uint32_t ticsCourants = lireU32(e + 10);
  uint32_t reference    = lireU32(e + 14);   /* heure du tic zéro, 0 si inconnue */

  /*  L'heure, prise ici et pas après le déversement.
   *
   *  C'était le défaut : `ticsCourants` était lu maintenant, l'heure
   *  quinze secondes plus tard, et chaque relevé héritait de la durée du
   *  transfert. Les deux doivent être relevés au même instant. */
  time_t maintenant = time(nullptr);

  /*  L'heure du tic zéro telle que la passerelle la mesure, maintenant.
   *
   *  C'est aussi la mesure de la dérive : la sonde publie SA référence,
   *  on calcule la nôtre, et l'écart entre les deux est tout le temps
   *  qu'elle a perdu ou gagné depuis son réglage. Gratuit, à chaque
   *  visite, sans rien demander à personne. */
  uint32_t origineMesuree = (uint32_t)maintenant - ticsCourants;
  long derive = 0;
  if (reference != 0 && maintenant >= 1700000000) {
    derive = (long)origineMesuree - (long)reference;
    if (derive > 30 || derive < -30) {
      trace("  dérive de l'horloge : %+ld s", derive);
    }
  }

  /*  Régler l'horloge de la sonde si elle ne l'a pas.
   *
   *  Tant qu'elle l'ignore, elle ne sait que compter depuis son réveil, et
   *  c'est la passerelle qui doit deviner les dates. Une fois réglée, la
   *  sonde date ses mesures elle-même — y compris celles prises pendant
   *  une coupure réseau de trois jours. C'est ce qui sépare un registre
   *  d'un graphique. */
  if (!(drapeaux & DRAPEAU_HORLOGE_OK) && maintenant >= 1700000000) {
    /*  Et c'est bien « l'heure moins les tics » qu'il faut envoyer.
     *
     *  La sonde range cette valeur telle quelle et la republie comme
     *  « référence unix ». Elle ne garde aucune trace du tic auquel elle
     *  correspondait. Le champ n'a donc qu'un sens possible : l'heure
     *  qu'il était quand le compteur valait zéro. Lui donner l'heure
     *  courante revient à décaler tous les relevés du temps de
     *  fonctionnement de la sonde — quarante minutes, un jour, selon
     *  depuis quand elle tourne.
     */
    uint32_t origine = (uint32_t)maintenant - ticsCourants;
    uint8_t regler[5] = { 0x01,
                          (uint8_t)( origine        & 0xFF),
                          (uint8_t)((origine >>  8) & 0xFF),
                          (uint8_t)((origine >> 16) & 0xFF),
                          (uint8_t)((origine >> 24) & 0xFF) };
    cCommande->writeValue(regler, sizeof(regler), true);
    trace("  horloge réglée sur la sonde");
    delay(150);
    reference = origine;
  }

  /*  La remettre à l'heure quand elle a dérivé — et pas n'importe quand.
   *
   *  Une sonde ne mesure pas le temps, elle le compte : elle additionne
   *  les secondes qu'elle a DEMANDÉES à son minuteur de veille, pas
   *  celles qui se sont écoulées. Or ce minuteur est cadencé par
   *  l'oscillateur RC interne de l'ESP32, dont la fréquence bouge de
   *  plusieurs pour cent avec la température. Une sonde posée à -18 °C
   *  et une passerelle à 20 °C ne vieillissent pas à la même vitesse.
   *  À cela s'ajoute l'arrondi du temps d'éveil, toujours au supérieur.
   *
   *  Rien ne corrigeait cela : l'horloge n'était réglée qu'une fois, au
   *  premier contact, et chaque date valait « référence + tics » pour
   *  toujours. Sur une semaine la dérive se compte en minutes, sur un an
   *  en heures — et un registre dont les heures sont fausses ne vaut rien
   *  devant un inspecteur.
   *
   *  Mais SEULEMENT le tampon vide. Changer la référence redate tous les
   *  relevés encore en attente, puisque leur date se calcule à partir
   *  d'elle. Un relevé déjà envoyé sous l'ancienne référence et renvoyé
   *  sous la nouvelle arriverait avec deux dates différentes : l'index
   *  unique du serveur n'y verrait pas un doublon, et le registre aurait
   *  deux lignes pour une seule mesure.
   */
  else if (reference != 0 && maintenant >= 1700000000 &&
           (derive > DERIVE_TOLEREE_S || derive < -DERIVE_TOLEREE_S)) {
    if (attente == 0) {
      uint8_t regler[5] = { 0x01,
                            (uint8_t)( origineMesuree        & 0xFF),
                            (uint8_t)((origineMesuree >>  8) & 0xFF),
                            (uint8_t)((origineMesuree >> 16) & 0xFF),
                            (uint8_t)((origineMesuree >> 24) & 0xFF) };
      cCommande->writeValue(regler, sizeof(regler), true);
      trace("  horloge remise à l'heure (%+ld s rattrapés)", derive);
      delay(150);
      reference = origineMesuree;
    } else {
      trace("  dérive à corriger, mais %u relevés en attente : on attend",
            (unsigned)attente);
      trace("  (redater maintenant créerait des doublons au registre)");
    }
  }

  if (attente == 0) {
    trace("  rien à prendre");
    clientBLE->disconnect(); return;
  }

  cHisto->registerForNotify(surHistorique);

  uint8_t ordre[3] = { 0x02, 0x00, 0x00 };          /* déverser depuis 0 */
  cCommande->writeValue(ordre, sizeof(ordre), true);

  uint32_t limite = millis() + 15000;
  while (!deversementFini && millis() < limite && clientBLE->isConnected()) {
    caresser();
    delay(20);
  }

  if (nbRecus == 0) {
    trace("  rien reçu");
    clientBLE->disconnect(); return;
  }

  if (maintenant < 1700000000 && reference == 0) {
    trace("  heure inconnue, on garde tout pour le tour suivant");
    clientBLE->disconnect(); return;
  }

  uint16_t aEnvoyer = (nbRecus > RELEVES_PAR_ENVOI) ? RELEVES_PAR_ENVOI : nbRecus;
  long refuses = -1;
  int code = pousser(vue.nom, ticsCourants, reference, aEnvoyer, maintenant, &refuses);
  trace("  %u relevés envoyés, code %d", (unsigned)aEnvoyer, code);

  /*  ET SEULEMENT MAINTENANT. Un acquittement envoyé avant la réponse du
   *  serveur efface dans la sonde des relevés que personne n'a reçus.
   *
   *  Le code HTTP ne suffit pas. Le serveur peut rendre 200 en ayant
   *  refusé un relevé du lot — une date inutilisable, par exemple. Celui-là
   *  n'entrera jamais, et l'acquitter le fait disparaître de la sonde :
   *  perdu sans trace. On regarde donc `refuses`.
   *
   *  Et surtout PAS `ecrits` : zéro écrit est un succès parfaitement
   *  normal quand on renvoie un lot déjà reçu dont la réponse s'était
   *  perdue. S'en servir comme critère d'échec ferait boucler la reprise
   *  à l'infini, sans jamais rien acquitter.
   *
   *  La règle tient en une phrase : SEUL UN ZÉRO CONFIRMÉ ACQUITTE.
   *  Un refus acquitte non. Une réponse qui ne dit rien acquitte non
   *  plus — `refuses` vaut alors -1, et une absence d'information n'est
   *  pas une bonne nouvelle. C'est la leçon de B02 : le serveur répondait
   *  déjà 200 en ayant tout jeté. Acquitter faute de savoir, c'est
   *  reconstruire ce défaut un étage plus haut.
   */
  bool serveurContent = (code >= 200 && code < 300);

  if (serveurContent && refuses > 0) {
    trace("  NON ACQUITTÉ : %ld relevé(s) refusés par le serveur", refuses);
    trace("  la sonde les garde ; on réessaiera au prochain tour");
    trace("  (le journal du serveur dit lequel et pourquoi)");
    clientBLE->disconnect();
    return;
  }

  if (serveurContent && refuses < 0) {
    /*  Le serveur a répondu 2xx mais sans dire ce qu'il a refusé : clé
     *  absente, corps tronqué, ou serveur antérieur à ce correctif.
     *  On ne peut pas distinguer « rien refusé » de « tout refusé ».
     *  La sonde garde donc tout. Rien n'est perdu : le lot repartira au
     *  prochain tour, et le serveur rejette les doublons de lui-même.
     *
     *  Si cette ligne revient à chaque tour, le serveur en face est trop
     *  ancien : il doit répondre {"ecrits":N,"refuses":M}. */
    trace("  NON ACQUITTÉ : le serveur ne dit pas combien il a refusé");
    trace("  (réponse sans \"refuses\" — serveur à mettre à jour)");
    clientBLE->disconnect();
    return;
  }

  if (serveurContent && clientBLE->isConnected()) {
    uint16_t jusqua = premierIndex + aEnvoyer - 1;
    uint8_t acquit[3] = { 0x03, (uint8_t)(jusqua & 0xFF), (uint8_t)(jusqua >> 8) };
    cCommande->writeValue(acquit, sizeof(acquit), true);
    trace("  acquitté jusqu'à %u", (unsigned)jusqua);
    delay(50);                          /* laisse la sonde écrire */
  } else {
    trace("  non acquitté : la sonde garde tout");
  }

  clientBLE->disconnect();
}

/* ============ Réseau ============ */

/*  Ce que la radio voit vraiment.
 *
 *  Au bout de trois échecs, cesser de deviner. Deux causes couvrent
 *  presque tous les cas, et elles ne se soignent pas pareil :
 *  le réseau n'est pas visible (nom mal écrit, ou borne en 5 GHz — la
 *  radio de l'ESP32 ne connaît que le 2,4 GHz), ou il est visible et
 *  c'est le mot de passe. Un balayage tranche en dix secondes.
 */
static void diagnosticWifi() {
  trace("Wi-Fi : balayage des réseaux visibles…");
  WiFi.disconnect(true, true);
  delay(200);

  int n = WiFi.scanNetworks();
  bool trouve = false;

  for (int i = 0; i < n; i++) {
    bool cest = (WiFi.SSID(i) == String(WIFI_SSID));
    if (cest) trouve = true;
    trace("  %s%-26s %4d dBm  canal %2d",
          cest ? "→ " : "  ", WiFi.SSID(i).c_str(),
          (int)WiFi.RSSI(i), WiFi.channel(i));
  }
  WiFi.scanDelete();

  if (n == 0) {
    trace("  aucun réseau du tout : antenne ou alimentation.");
  } else if (!trouve) {
    trace("  « %s » absent de la liste.", WIFI_SSID);
    trace("  → nom exact (majuscules comprises) ? borne en 5 GHz ?");
    trace("    l'ESP32 ne voit que le 2,4 GHz.");
  } else {
    trace("  « %s » est bien là. C'est donc le mot de passe.", WIFI_SSID);
  }
}

/*  Choisir soi-même la borne, au lieu de laisser la box choisir.
 *
 *  Une box récente regroupe ses bandes sous un seul nom et oriente les
 *  appareils d'une bande à l'autre. Un téléphone suit. L'ESP32, qui ne
 *  connaît que le 2,4 GHz, se fait renvoyer vers une bande qu'il ne voit
 *  pas : l'échange d'authentification commence et n'aboutit jamais —
 *  motif 2, « authentification expirée », en boucle, avec une clé pourtant
 *  juste (une mauvaise clé donnerait 15 ou 202, pas 2).
 *
 *  Le remède : balayer, choisir soi-même la borne la plus forte qui porte
 *  ce nom, et s'y accrocher par son adresse et son canal. La box ne peut
 *  plus rien proposer d'autre.
 */
static uint8_t borneAdresse[6];
static int32_t borneCanal = 0;

static bool chercherBorne() {
  int n = WiFi.scanNetworks();
  int     choisi = -1;
  int32_t force  = -1000;

  for (int i = 0; i < n; i++) {
    if (WiFi.SSID(i) != String(WIFI_SSID)) continue;
    if (WiFi.RSSI(i) > force) { force = WiFi.RSSI(i); choisi = i; }
  }

  if (choisi < 0) {
    WiFi.scanDelete();
    trace("Wi-Fi : « %s » introuvable au balayage", WIFI_SSID);
    return false;
  }

  memcpy(borneAdresse, WiFi.BSSID(choisi), 6);
  borneCanal = WiFi.channel(choisi);
  trace("Wi-Fi : borne %02X:%02X:%02X:%02X:%02X:%02X, canal %d, %d dBm",
        borneAdresse[0], borneAdresse[1], borneAdresse[2],
        borneAdresse[3], borneAdresse[4], borneAdresse[5],
        (int)borneCanal, (int)force);
  WiFi.scanDelete();
  return true;
}

static uint8_t echecsWifi = 0;
static bool     otaPret     = false;   /* défini ici : assurerWifi le remet à faux */
static volatile bool otaEnCours = false;  /* un transfert est commencé, on ne lâche pas */

/*  Le motif que donne la pile elle-même.
 *
 *  « statut 6 » ne dit rien : c'est « déconnecté », quelle qu'en soit la
 *  cause. La couche ESP-IDF, elle, connaît la vraie raison et la publie
 *  dans un événement. Elle distingue le mot de passe faux de la borne
 *  introuvable — deux pannes qui ne se soignent pas pareil et qu'on a
 *  passé une matinée à confondre.
 */
static const char* motifWifi(uint8_t r) {
  switch (r) {
    case 2:   return "authentification expirée";
    case 4:   return "inactivité";
    case 15:  return "MOT DE PASSE REFUSÉ (échec de la poignée de main)";
    case 201: return "BORNE INTROUVABLE (nom exact ? bande 2,4 GHz ?)";
    case 202: return "MOT DE PASSE REFUSÉ";
    case 203: return "association refusée par la borne";
    case 204: return "poignée de main sans réponse";
    case 205: return "connexion abandonnée par la borne";
    default:  return "autre";
  }
}

static void surEvenementWifi(WiFiEvent_t ev, WiFiEventInfo_t info) {
  if (ev == ARDUINO_EVENT_WIFI_STA_DISCONNECTED) {
    uint8_t r = info.wifi_sta_disconnected.reason;
    trace("Wi-Fi : refusé — %s (motif %u)", motifWifi(r), (unsigned)r);
  }
}

static void annoncerWifi() {
  echecsWifi = 0;
  trace("Wi-Fi : %s  (canal %d, %d dBm)",
        WiFi.localIP().toString().c_str(), WiFi.channel(), (int)WiFi.RSSI());
}

static void assurerWifi() {
  if (WiFi.status() == WL_CONNECTED) return;

  /*  D'abord, ne rien faire.
   *
   *  Une borne éjecte régulièrement une station qu'elle juge inactive
   *  (motif 4). La pile ESP32 se reconnecte alors d'elle-même en quelques
   *  secondes. Démonter la liaison à cet instant pour en relancer une
   *  autre, c'est produire un motif 8 — « la station s'en va » — et se
   *  déconnecter soi-même d'un réseau qui marchait. Puis un motif 7, la
   *  borne recevant des trames d'une station qu'elle ne reconnaît plus.
   *
   *  Le remède est de la patience : huit secondes avant d'intervenir.
   */
  uint32_t patience = millis() + 8000;
  while (WiFi.status() != WL_CONNECTED && millis() < patience) { caresser(); delay(250); }
  if (WiFi.status() == WL_CONNECTED) { annoncerWifi(); return; }

  /*  Statut 0 : une association est DÉJÀ en cours.
   *
   *  C'est le piège. La couper pour en relancer une autre, c'est
   *  précisément ce qui produit « sta is connecting, cannot set config »,
   *  et la nouvelle tentative n'a jamais lieu. Sur une borne lente, ou
   *  quand le BLE occupe l'antenne, une association met plus que nos
   *  vingt secondes : il faut la laisser aboutir, pas la relancer.
   */
  if (WiFi.status() == WL_IDLE_STATUS) {
    uint32_t fin = millis() + 12000;
    while (WiFi.status() == WL_IDLE_STATUS && millis() < fin) { caresser(); delay(250); }
    if (WiFi.status() == WL_CONNECTED) { annoncerWifi(); return; }
  }

  /*  Repartir d'un état propre, et c'est le cœur du problème.
   *
   *  Un deuxième WiFi.begin() lancé pendant que la pile est encore « en
   *  train de se connecter » est refusé net :
   *
   *      E wifi:sta is connecting, cannot set config
   *
   *  La tentative suivante n'a alors même pas lieu : on attend vingt
   *  secondes pour rien, indéfiniment. Il faut couper avant de relancer.
   */
  WiFi.persistent(false);               /* ne pas user la flash à chaque essai */

  /*  Couper vraiment, et attendre que ce soit fait.
   *
   *  `disconnect()` rend la main avant que la pile ait fini : relancer
   *  `begin()` dans la foulée donne « sta is connecting, cannot set
   *  config », et la tentative n'a pas lieu. On attend que le statut
   *  quitte l'état « en cours » avant de repartir. */
  WiFi.disconnect(false, false);
  uint32_t finCoupure = millis() + 2000;
  while (WiFi.status() == WL_IDLE_STATUS && millis() < finCoupure) { caresser(); delay(100); }
  delay(300);

  trace("Wi-Fi : connexion à %s", WIFI_SSID);
  WiFi.mode(WIFI_STA);
  WiFi.setSleep(false);                 /* une passerelle au secteur ne dort pas */
  WiFi.setAutoReconnect(true);          /* qu'elle se rattrape sans nous */

  /*  Baisser l'émission avant d'associer.
   *
   *  Le pic d'émission à pleine puissance dépasse 300 mA. Une prise USB
   *  d'ordinateur avec un câble long ne suit pas toujours : la tension
   *  tombe le temps de l'échange, et l'authentification expire — le même
   *  motif 2, pour une cause entièrement différente. 13 dBm porte encore
   *  à travers deux cloisons et tire bien moins.
   */
  WiFi.setTxPower(WIFI_POWER_13dBm);

  if (chercherBorne()) WiFi.begin(WIFI_SSID, WIFI_MDP, borneCanal, borneAdresse, true);
  else                 WiFi.begin(WIFI_SSID, WIFI_MDP);

  uint32_t limite = millis() + 20000;
  while (WiFi.status() != WL_CONNECTED && millis() < limite) { caresser(); delay(250); }

  if (WiFi.status() == WL_CONNECTED) { annoncerWifi(); return; }

  /* 1 = réseau introuvable, 4 = refus d'association (souvent le mot de
     passe), 5 = lien perdu, 6 = déconnecté. */
  otaPret = false;      /* il faudra ré-annoncer le service en se reconnectant */
  trace("Wi-Fi : échec (statut %d), nouvelle tentative au prochain tour",
        (int)WiFi.status());

  if (++echecsWifi == 3) diagnosticWifi();
}

/* ============ L'heure ============ */

/*  Pourquoi tout ce travail pour une date.
 *
 *  La passerelle refuse de dater un relevé sans heure sûre, et c'est la
 *  seule attitude tenable : un registre sanitaire avec des dates inventées
 *  ne vaut rien devant un contrôle, et les relevés ne sont pas perdus —
 *  la sonde les garde tant que personne ne les acquitte.
 *
 *  Reste à obtenir l'heure. NTP d'abord, c'est fait pour. Mais une box
 *  peut filtrer le port 123, un réseau d'entreprise encore plus souvent.
 *  Alors on se rabat sur l'en-tête `Date` que porte toute réponse HTTP :
 *  la source devient le serveur qui enregistre le registre, ce qui est
 *  plus cohérent, pas moins.
 */

static bool heureConnue() { return time(nullptr) >= 1700000000; }

static void poserHeure(time_t t) {
  struct timeval tv;
  tv.tv_sec  = t;
  tv.tv_usec = 0;
  settimeofday(&tv, nullptr);
}

static void tracerHeure(const char* source) {
  time_t t = time(nullptr);
  struct tm local;
  localtime_r(&t, &local);
  char quand[32];
  strftime(quand, sizeof(quand), "%d/%m/%Y %H:%M:%S", &local);
  trace("heure (%s) : %s", source, quand);
}

/*  « Wed, 09 Dec 2026 18:12:33 GMT » → secondes depuis 1970.
 *
 *  Conversion faite à la main plutôt qu'avec timegm() : cette fonction
 *  n'existe pas partout, et un décalage d'une heure sur un registre
 *  réglementaire n'est pas une broutille.
 */
static time_t depuisDateHttp(const String& brut) {
  if (brut.length() < 25) return 0;

  char mois[4] = {0};
  int jour = 0, annee = 0, h = 0, mn = 0, sec = 0;

  /* On saute le nom du jour, qui ne nous apprend rien. */
  const char* p = strchr(brut.c_str(), ' ');
  if (!p) return 0;
  if (sscanf(p + 1, "%d %3s %d %d:%d:%d", &jour, mois, &annee, &h, &mn, &sec) != 6)
    return 0;

  static const char* noms = "JanFebMarAprMayJunJulAugSepOctNovDec";
  const char* trouve = strstr(noms, mois);
  if (!trouve) return 0;
  int m = (trouve - noms) / 3 + 1;

  if (annee < 2024 || annee > 2100) return 0;

  /* Jours écoulés depuis le 1er janvier 1970 (algorithme des jours civils). */
  int a = annee - (m <= 2 ? 1 : 0);
  int ere = (a >= 0 ? a : a - 399) / 400;
  unsigned aDansEre = (unsigned)(a - ere * 400);
  unsigned jDansAnnee = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + jour - 1;
  unsigned jDansEre = aDansEre * 365 + aDansEre / 4 - aDansEre / 100 + jDansAnnee;
  long jours = (long)ere * 146097 + (long)jDansEre - 719468;

  return (time_t)jours * 86400 + h * 3600 + mn * 60 + sec;
}

static time_t heureDuServeur() {
  HTTPClient http;
  bool ouvert;

#if VERIFIER_CERTIFICAT
  WiFiClientSecure clientTls;
  clientTls.setCACert(CERTIFICAT_RACINE);
  ouvert = http.begin(clientTls, SERVEUR_URL);
#else
  /*  setInsecure() accepte n'importe quel certificat, y compris celui d'un
   *  intrus qui se ferait passer pour le serveur. Acceptable sur l'établi,
   *  jamais chez un client. Le démarrage le dit à voix haute. */
  static WiFiClientSecure clientLache;
  clientLache.setInsecure();
  ouvert = (String(SERVEUR_URL).startsWith("https"))
         ? http.begin(clientLache, SERVEUR_URL)
         : http.begin(SERVEUR_URL);
#endif
  if (!ouvert) return 0;

  const char* entetes[] = { "Date" };
  http.collectHeaders(entetes, 1);
  http.setConnectTimeout(6000);
  http.setTimeout(8000);
  http.addHeader("Authorization", "Bearer " SERVEUR_JETON);

  /*  Le code de retour nous est égal : même un refus porte sa date.
   *  C'est l'en-tête qu'on vient chercher, pas le contenu. */
  int code = http.sendRequest("HEAD");
  if (code <= 0) code = http.GET();

  String date = http.header("Date");
  http.end();

  if (date.length() == 0) return 0;
  return depuisDateHttp(date);
}

static void assurerHeure() {
  if (heureConnue() || WiFi.status() != WL_CONNECTED) return;

  setenv("TZ", "CET-1CEST,M3.5.0,M10.5.0/3", 1);
  tzset();

  /* 1. NTP, avec un serveur français en tête. */
  configTzTime("CET-1CEST,M3.5.0,M10.5.0/3",
               "fr.pool.ntp.org", "pool.ntp.org", "time.google.com");

  uint32_t fin = millis() + 8000;
  while (!heureConnue() && millis() < fin) { caresser(); delay(250); }
  if (heureConnue()) { tracerHeure("NTP"); return; }

  /* 2. L'en-tête Date du serveur. */
  trace("NTP muet, on demande l'heure au serveur");
  time_t t = heureDuServeur();
  if (t >= 1700000000) {
    poserHeure(t);
    tracerHeure("serveur");
    return;
  }

  trace("heure introuvable : le serveur %s répond-il ?", SERVEUR_URL);
  trace("  (récepteur lancé ? adresse du Mac toujours la bonne ?)");
}

/* ============ Mise à jour par le réseau ============ */

/*  Pourquoi l'OTA n'est pas un confort.
 *
 *  Une passerelle finit derrière un frigo, dans la cuisine d'un client, à
 *  trente kilomètres. Sans mise à jour par le réseau, le moindre correctif
 *  demande un déplacement et un câble. À dix restaurants c'est pénible, à
 *  cinquante c'est impossible — et un produit qu'on ne peut pas corriger
 *  n'est pas un produit.
 *
 *  Le mécanisme protège de lui-même : le nouveau programme est écrit dans
 *  une SECONDE partition pendant que l'ancienne tourne. Ce n'est qu'une
 *  fois la réception complète et vérifiée qu'un drapeau bascule. Un
 *  transfert coupé ne laisse donc jamais une carte morte — contrairement
 *  au câble.
 *
 *  Contrepartie : il faut deux emplacements de programme. Choisir dans
 *  Arduino « Minimal SPIFFS (1.9MB APP with OTA) » et non « Huge APP »,
 *  qui n'en a qu'un.
 */

static void preparerOTA() {
  if (otaPret || WiFi.status() != WL_CONNECTED) return;

  ArduinoOTA.setHostname(NOM_OTA);
  ArduinoOTA.setPassword(MDP_OTA);   /* sans quoi n'importe qui sur le réseau
                                        de la cuisine reprogrammerait la boîte */

  ArduinoOTA.onStart([]() {
    /*  Rendre l'antenne, entièrement.
     *
     *  Arrêter le balayage ne suffit pas : le contrôleur BLE reste allumé
     *  et continue de réserver des créneaux radio. Sur 1,8 Mo à
     *  transférer, ça finit par couper le flux — l'erreur 3, réception
     *  interrompue. On éteint donc le Bluetooth pour de bon : la carte
     *  redémarre de toute façon à la fin du transfert, et en cas d'échec
     *  on la redémarre nous-mêmes. */
    if (clientBLE && clientBLE->isConnected()) clientBLE->disconnect();
    BLEDevice::getScan()->stop();
    BLEDevice::deinit(true);
    delay(100);
    otaEnCours = true;
    trace("OTA : réception du nouveau programme…");
  });
  ArduinoOTA.onProgress([](unsigned int recu, unsigned int total) {
    static uint8_t dernier = 255;
    uint8_t pourcent = (uint8_t)(recu * 100UL / total);
    if (pourcent / 10 != dernier) { dernier = pourcent / 10; trace("  %u %%", pourcent); }
  });
  ArduinoOTA.onEnd([]() {
    otaEnCours = false;
    trace("OTA : reçu et vérifié, redémarrage");
  });
  ArduinoOTA.onError([](ota_error_t e) {
    /*  Le Bluetooth est éteint depuis le début du transfert : la
     *  passerelle ne sait plus écouter les sondes. Inutile de la laisser
     *  tourner à moitié — on redémarre sur l'ancienne version, qui est
     *  intacte, et la collecte reprend en quelques secondes. */
    otaEnCours = false;
    trace("OTA : échec (%u), redémarrage sur l'ancienne version", (unsigned)e);
    delay(300);
    ESP.restart();
  });

  ArduinoOTA.begin();
  otaPret = true;
  trace("OTA prêt : %s.local — %s",
        NOM_OTA, WiFi.localIP().toString().c_str());
}

/*  La fenêtre d'écoute.
 *
 *  `handle()` doit être appelé souvent, et le reste du tour est bloquant :
 *  un balayage BLE, un déversement, une requête HTTP. On réserve donc la
 *  pause entre deux tours à l'OTA, et jamais moins de dix secondes —
 *  l'outil de téléversement attend une invitation pendant une dizaine de
 *  secondes avant d'abandonner. Une fenêtre plus courte ferait rater un
 *  téléversement sur deux.
 */
static void fenetreOTA(uint32_t duree) {
  if (duree < 10000UL) duree = 10000UL;
  uint32_t fin = millis() + duree;

  /*  On ne referme pas la fenêtre sur un transfert commencé.
   *
   *  C'était le défaut : dix secondes d'écoute, puis retour au balayage —
   *  y compris au milieu d'une mise à jour. Tant que le binaire tenait
   *  dans ce délai, ça passait. Depuis qu'il fait 1,8 Mo, le transfert
   *  était coupé en route, à 70 % puis à 33 %, selon la vitesse du moment.
   *
   *  Le temps imparti borne l'ATTENTE, pas le transfert.
   */
  while (millis() < fin || otaEnCours) {
    caresser();        /* un transfert de 1,8 Mo dure plus que le delai */
    ArduinoOTA.handle();
    delay(5);
  }
}

/* ============ Programme ============ */

void setup() {
#if TRACE
  Serial.begin(115200);
  delay(200);
#endif
  armerChienDeGarde();

  trace("\npasserelle %s", NOM_PASSERELLE);

  /*  Pourquoi la carte vient de démarrer.
   *
   *  Une passerelle au secteur n'est pas censée redémarrer. Quand elle le
   *  fait au milieu d'une connexion Wi-Fi, la cause est presque toujours
   *  la tension : l'émission demande une pointe de 300 mA que tous les
   *  ports USB ne fournissent pas, et la puce se protège. C'est
   *  indiscernable d'un problème de réseau si on ne le demande pas.
   */
  switch (esp_reset_reason()) {
    case ESP_RST_POWERON:  trace("démarrage : mise sous tension"); break;
    case ESP_RST_SW:       trace("démarrage : après téléversement"); break;
    case ESP_RST_BROWNOUT: trace("démarrage : CHUTE DE TENSION — "
                                 "câble ou alimentation insuffisants"); break;
    case ESP_RST_PANIC:    trace("démarrage : plantage du programme"); break;
    case ESP_RST_INT_WDT:
    case ESP_RST_TASK_WDT:
    case ESP_RST_WDT:      trace("démarrage : chien de garde"); break;
    default:               trace("démarrage : autre (%d)",
                                 (int)esp_reset_reason()); break;
  }

#if !VERIFIER_CERTIFICAT
  /*  Dit une fois par démarrage, et pas à chaque envoi : assez pour qu'on
   *  ne l'oublie pas, assez peu pour qu'on le lise encore. */
  trace("");
  trace("  ATTENTION : certificat du serveur NON vérifié.");
  trace("  Les relevés et le jeton d'accès partent sans garantie");
  trace("  sur l'identité du serveur. Établi seulement.");
  trace("  Chez un client : VERIFIER_CERTIFICAT 1 dans config.h.");
  trace("");
#endif

  WiFi.onEvent(surEvenementWifi);
  assurerWifi();

  BLEDevice::init("");
  clientBLE = BLEDevice::createClient();
  /* 517 octets : vingt relevés par paquet au lieu de deux. Sur une sonde
     qui en a cinq cents en réserve, c'est la différence entre dix secondes
     et deux minutes de déversement. */
  BLEDevice::setMTU(517);
}

void loop() {
  caresser();          /* un tour complet s'est bien deroule */
  assurerWifi();
  assurerHeure();
  preparerOTA();

  BLEScan* scan = BLEDevice::getScan();
  /* Balayage ACTIF, et c'est indispensable : les données constructeur
     voyagent dans la réponse au scan, pas dans l'annonce. En passif, on ne
     saurait jamais combien de relevés attendent. */
  scan->setActiveScan(true);
  scan->setInterval(100);
  scan->setWindow(99);
  scan->start(DUREE_BALAYAGE_S, false);

  retenirSondes(scan);

  scan->stop();
  scan->clearResults();   /* libère les objets de la pile BLE ; les nôtres
                             sont des copies, ils survivent */

  if (nbTrouvees == 0) {
    /*  Deux silences très différents, et les confondre fait perdre une
     *  soirée : « je n'entends aucune sonde » n'a rien à voir avec
     *  « j'en entends une, elle n'a rien à donner ». */
    if (sondesVues == 0) trace("aucune sonde entendue (%d appareils BLE alentour)", appareilsVus);
    else                 trace("%u sonde(s) entendue(s), aucune n'a de relevé en attente",
                               (unsigned)sondesVues);
  } else {
    /* Une sonde à la fois : les deux radios de l'ESP32 partagent une
       antenne, et parler en Wi-Fi pendant qu'on écoute en Bluetooth fait
       chuter les deux. */
    for (uint8_t i = 0; i < nbTrouvees; i++) traiter(trouvees[i]);
  }

  oublierSondes();

  /* La pause sert à deux choses : laisser respirer la radio, et écouter
     une éventuelle mise à jour. */
  fenetreOTA(PAUSE_ENTRE_TOURS_S * 1000UL);
}
