/*
 *  sonde-nrf54-arduino.ino — la sonde nordique, premier palier.
 *
 *  ───────────────────────────────────────────────────────────────────────
 *  POURQUOI UN CROQUIS ARDUINO ET PAS ZEPHYR
 *  ───────────────────────────────────────────────────────────────────────
 *
 *  Les XIAO nRF54LM20A se flashent très bien depuis l'IDE Arduino, avec
 *  la bibliothèque Bluefruit. C'est l'outillage déjà en place sur le Mac,
 *  et il n'y a aucune raison d'imposer le nRF Connect SDK, qui est lourd
 *  à installer et sans bénéfice ici.
 *
 *  Ce qui compte n'a jamais été l'outillage : ce sont LES OCTETS. Ils
 *  vivent dans protocole.c, en C pur, partagé avec la version Zephyr et
 *  vérifié par 70 essais qui tournent sur un ordinateur de bureau. Le
 *  croquis ne fait que les poser dans les bons champs Bluetooth.
 *
 *  ───────────────────────────────────────────────────────────────────────
 *  CE QUE CE PALIER FAIT, ET CE QU'IL NE FAIT PAS
 *  ───────────────────────────────────────────────────────────────────────
 *
 *  Il annonce, correctement. Rien d'autre : pas de GATT, pas de veille,
 *  pas de capteur.
 *
 *  Le but est d'obtenir UNE ligne dans la trace de la passerelle :
 *
 *      vue HACCP-SIM-xxxx, N relevés en attente, -xx dBm
 *
 *  au lieu de « aucune sonde entendue ». Tant que cette ligne n'apparaît
 *  pas, écrire le GATT ne sert à rien.
 *
 *  Pourquoi le croquis de simulation précédent était écarté, et ce palier
 *  non — les quatre critères du filtre de la passerelle :
 *
 *      | critère             | avant        | maintenant       |
 *      | UUID de service     | absent       | e9ea0001-… posé  |
 *      | type de donnée      | 0x16 service | 0xFF constructeur|
 *      | longueur            | 8 octets     | 11 octets        |
 *      | fabricant           | absent       | FFFF             |
 *
 *  ───────────────────────────────────────────────────────────────────────
 *  CETTE CARTE N'EST PAS UNE SONDE
 *  ───────────────────────────────────────────────────────────────────────
 *
 *  La température publiée est TIRÉE AU HASARD. Aucun capteur n'est
 *  branché. Un chiffre inventé qui entre dans un registre sanitaire est
 *  une faute grave : le registre est une pièce que lit un inspecteur, et
 *  rien ne distingue après coup une mesure d'une invention.
 *
 *  D'où le nom « HACCP-SIM-… » : le préfixe traverse la passerelle, le
 *  serveur et l'application. Un relevé simulé ne peut pas se faire passer
 *  pour une mesure.
 *
 *  ───────────────────────────────────────────────────────────────────────
 *  AVERTISSEMENT
 *  ───────────────────────────────────────────────────────────────────────
 *
 *  Ce croquis n'a jamais été compilé : il n'y a pas de chaîne Arduino
 *  nRF54 dans l'environnement où il a été écrit. Attendez-vous à corriger
 *  un nom de constante au premier téléversement. La logique de protocole,
 *  elle, est éprouvée à part.
 */

#include <Arduino.h>
#include <bluefruit.h>

extern "C" {
  #include "protocole.h"
}

/* ============ Simulation ============ */

/*  À 1 : la température est inventée, et la carte le dit dans son nom.
 *  À 0 : il faudrait un vrai capteur, et il n'y en a pas encore.
 *
 *  L'arrêt de compilation n'est pas une négligence, c'est la garde : sans
 *  lui, il suffirait d'un réglage pour obtenir une carte qui publie du
 *  hasard sans plus rien pour le signaler. */
#define SONDE_SIMULEE 1

#if !SONDE_SIMULEE
  #error "Aucun capteur n'est encore ecrit pour le nRF54. Ecrivez lireTemperature() avant de passer SONDE_SIMULEE a 0."
  #define PREFIXE_NOM "HACCP"
#else
  #define PREFIXE_NOM "HACCP-SIM"
#endif

/* ============ Le budget des 31 octets ============ */

/*  Une annonce Bluetooth tient dans 31 octets, et la réponse au scan dans
 *  31 autres. Tout ne rentre pas du même côté :
 *
 *      annonce      : drapeaux 3 + UUID 18            = 21 / 31
 *      réponse scan : constructeur 13 + nom 16        = 29 / 31
 *
 *  Mettre les trois dans l'annonce ferait 34 octets : la pile refuse, et
 *  la carte reste muette sans rien dire. La passerelle fait un balayage
 *  actif, elle reçoit donc les deux trames et les réunit. */

/*  L'UUID e9ea0001-6d2c-4f8b-9a35-0b7c1d4e5f60, en petit-boutiste :
 *  c'est l'ordre qu'exige le champ d'annonce, donc l'octet de poids
 *  faible d'abord. Le lire à l'endroit rendrait la sonde invisible. */
static const uint8_t UUID_SERVICE_LE[16] = {
  0x60, 0x5f, 0x4e, 0x1d, 0x7c, 0x0b, 0x35, 0x9a,
  0x8b, 0x4f, 0x2c, 0x6d, 0x01, 0x00, 0xea, 0xe9
};

/* ============ Identité ============ */

/*  Le nom doit commencer par « HACCP » : c'est ce que la passerelle
 *  regarde pour décider si un appareil écarté mérite d'être signalé dans
 *  sa trace. Sans ce préfixe, une sonde rejetée disparaît en silence et
 *  le diagnostic devient impossible.
 *
 *  Le suffixe vient de l'adresse Bluetooth, propre à la puce : un seul
 *  croquis pour toutes les cartes, aucune personnalisation au flashage. */
static char nomComplet[20];

static void composerLeNom() {
  uint8_t adresse[6] = {0};
  Bluefruit.getAddr(adresse);
  uint16_t court = (uint16_t)((adresse[5] << 8) | adresse[4]);
  snprintf(nomComplet, sizeof nomComplet, PREFIXE_NOM "-%04X", court);
}

/* ============ L'état publié ============ */

static ProtoEtat etat;
static uint8_t   annonceBrute[PROTO_TAILLE_ANNONCE];

static void poserLesTrames() {
  proto_ecrire_annonce(annonceBrute, &etat);

  Bluefruit.Advertising.stop();
  Bluefruit.Advertising.clearData();
  Bluefruit.ScanResponse.clearData();

  Bluefruit.Advertising.addFlags(BLE_GAP_ADV_FLAGS_LE_ONLY_GENERAL_DISC_MODE);
  Bluefruit.Advertising.addData(BLE_GAP_AD_TYPE_128BIT_SERVICE_UUID_COMPLETE,
                                UUID_SERVICE_LE, sizeof UUID_SERVICE_LE);

  Bluefruit.ScanResponse.addData(BLE_GAP_AD_TYPE_MANUFACTURER_SPECIFIC_DATA,
                                 annonceBrute, PROTO_TAILLE_ANNONCE);
  Bluefruit.ScanResponse.addName();

  /*  Intervalle en unités de 0,625 ms : 32 → 20 ms, 244 → 152 ms.
   *  Rapide tant que la carte est au secteur ; la veille profonde et un
   *  intervalle économe viendront au troisième palier. */
  Bluefruit.Advertising.setInterval(32, 244);
  Bluefruit.Advertising.start(0);   /* 0 : sans limite de durée */
}

/* ============ Programme ============ */

void setup() {
  Serial.begin(115200);

  /*  Sur ces cartes, le port série passe par l'USB : `Serial.begin` rend
   *  la main tout de suite, mais le lien met une seconde à s'établir.
   *  Tout ce qui est écrit avant est perdu — d'où un moniteur vide qui
   *  laisse croire que la carte ne démarre pas.
   *
   *  On attend donc, mais pas indéfiniment : une sonde posée dans un
   *  frigo n'a aucun ordinateur au bout du câble, et elle ne doit pas
   *  rester bloquée là pour autant. Deux secondes, puis on continue. */
  for (uint32_t debut = millis(); !Serial && millis() - debut < 2000; ) {
    delay(10);
  }
  delay(200);   /* le temps que le moniteur du Mac s'accroche */

  Bluefruit.begin();
  Bluefruit.setTxPower(4);

  composerLeNom();
  Bluefruit.setName(nomComplet);

  /*  Un état de départ qui se voit. L'attente est non nulle à dessein :
   *  la passerelle ignore une sonde qui n'a rien à donner, et le but de
   *  ce palier est justement qu'elle se manifeste. */
  memset(&etat, 0, sizeof etat);
  etat.drapeaux       = 0;                       /* horloge pas réglée */
  etat.pile_mv        = 3000;
  etat.pile_pct       = 100;
  etat.intervalle_min = 30;
  etat.temperature    = 412;                     /* +4,12 °C, INVENTÉE */
  etat.attente        = 1;
  etat.tics           = 0;
  etat.reference      = 0;
  etat.etalonnage     = 0;
  etat.humidite       = PROTO_HUMIDITE_INVALIDE; /* pas d'hygromètre ici */

  poserLesTrames();

  Serial.println(F("================================================"));
  Serial.println(F("  CARTE D'ESSAI — LA TEMPERATURE EST INVENTEE"));
  Serial.println(F("  aucun capteur branche, ne rien consigner"));
  Serial.println(F("================================================"));
  Serial.print(F("nom : "));        Serial.println(nomComplet);
  Serial.print(F("annonce : "));    Serial.print(PROTO_TAILLE_ANNONCE);
  Serial.println(F(" octets constructeur, fabricant FFFF"));
  Serial.print(F("la passerelle doit afficher : vue "));
  Serial.print(nomComplet);
  Serial.println(F(", 1 releves en attente"));
}

/*  Le tic avance et la température bouge : sans variation, on ne
 *  distingue pas une carte vivante d'une trame figée en mémoire. Ce n'est
 *  pas une mesure, c'est un signe de vie. */
void loop() {
  delay(10000);

  etat.tics += 10;
  etat.temperature = (int16_t)(400 + (int16_t)random(0, 40));
  if (etat.attente < 500) etat.attente++;

  poserLesTrames();
}
