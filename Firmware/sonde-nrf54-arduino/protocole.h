/*
 *  protocole.h — les trames de HACCP Pocket, sans la moindre pile BLE.
 *
 *  ───────────────────────────────────────────────────────────────────────
 *  POURQUOI CE FICHIER EXISTE
 *  ───────────────────────────────────────────────────────────────────────
 *
 *  Les cartes nRF54 sont des puces Nordic : ni BLEDevice, ni Preferences,
 *  ni esp_sleep. Le firmware de la sonde ESP32 ne peut pas y tourner, et
 *  il faut donc en écrire un second.
 *
 *  Mais ce qui doit rester identique au bit près, ce n'est pas le code de
 *  veille ni la façon d'annoncer : ce sont les OCTETS. Si une sonde
 *  nordique décale un champ d'un rang, la passerelle l'écarte en silence
 *  et personne ne comprend pourquoi.
 *
 *  Ce fichier isole donc tout ce qui est protocole, en C pur, sans aucune
 *  dépendance. Conséquence : il se compile sur un ordinateur de bureau, et
 *  les trames se vérifient octet par octet AVANT de flasher quoi que ce
 *  soit. C'est tout l'intérêt — le risque du portage n'est pas le sommeil
 *  profond, c'est l'ordre des champs.
 *
 *  Il sert aux deux firmwares. Celui de l'ESP32 peut l'adopter à son tour.
 *
 *  Référence : Docs/PROTOCOLE-BLE-v2.md, qui fait foi. En cas de
 *  désaccord entre ce fichier et lui, c'est lui qui a raison.
 */

#ifndef PROTOCOLE_HACCP_H
#define PROTOCOLE_HACCP_H

#include <stdint.h>
#include <stddef.h>

/* ============ Identifiants ============ */

#define PROTO_UUID_SERVICE    "e9ea0001-6d2c-4f8b-9a35-0b7c1d4e5f60"
#define PROTO_UUID_ETAT       "e9ea0002-6d2c-4f8b-9a35-0b7c1d4e5f60"
#define PROTO_UUID_HISTORIQUE "e9ea0003-6d2c-4f8b-9a35-0b7c1d4e5f60"
#define PROTO_UUID_COMMANDE   "e9ea0004-6d2c-4f8b-9a35-0b7c1d4e5f60"

#define PROTO_VERSION 2

/*  Identifiant constructeur 0xFFFF : réservé par le Bluetooth SIG aux
 *  essais, et c'est ce que la passerelle exige. Le changer rend toutes
 *  les sondes invisibles. */
#define PROTO_FABRICANT 0xFFFF

/* ============ Valeurs d'absence ============ */

/*  Jamais zéro pour dire « pas de mesure » : zéro degré est une
 *  température parfaitement plausible en chambre froide. */
#define PROTO_TEMPERATURE_INVALIDE ((int16_t)0x8000)
#define PROTO_HUMIDITE_INVALIDE    ((uint16_t)0xFFFF)

/* ============ Drapeaux ============ */

#define PROTO_HORLOGE_OK    0x01
#define PROTO_ALERTE_T      0x02
#define PROTO_PILE_FAIBLE   0x04
#define PROTO_TAMPON_PLEIN  0x08
#define PROTO_CAPTEUR_HS    0x10   /* capteur de température muet */
#define PROTO_REVEIL_MANUEL 0x20
#define PROTO_HYGRO_HS      0x40   /* capteur d'humidité muet */
#define PROTO_ALERTE_HR     0x80

/* ============ Tailles ============ */

#define PROTO_TAILLE_ANNONCE    11   /* 0xFFFF compris */
#define PROTO_TAILLE_ETAT       22
#define PROTO_TAILLE_ENTETE_HIS  4
#define PROTO_TAILLE_RELEVE     10
#define PROTO_RELEVES_MAX_PAQUET 20

/* ============ Structures ============ */

/*  L'état courant de la sonde. Les deux trames qu'elle publie — l'annonce
 *  et la caractéristique d'état — en sont deux vues. */
typedef struct {
  uint8_t  drapeaux;
  uint16_t pile_mv;
  uint8_t  pile_pct;
  uint8_t  intervalle_min;
  int16_t  temperature;      /* ×100, ou PROTO_TEMPERATURE_INVALIDE */
  uint16_t attente;          /* relevés non acquittés */
  uint32_t tics;             /* secondes depuis le premier démarrage */
  uint32_t reference;        /* heure unix du tic zéro, 0 si inconnue */
  int16_t  etalonnage;       /* ×100 */
  uint16_t humidite;         /* ×100, ou PROTO_HUMIDITE_INVALIDE */
} ProtoEtat;

typedef struct {
  uint32_t tics;
  int16_t  temperature;
  uint8_t  pile_pct;
  uint8_t  drapeaux;
  uint16_t humidite;
} ProtoReleve;

/* ============ Commandes ============ */

typedef enum {
  PROTO_CMD_INCONNUE = 0,
  PROTO_CMD_HORLOGE,          /* 0x01 : régler l'heure du tic zéro */
  PROTO_CMD_DEVERSER,         /* 0x02 : envoyer l'historique depuis un index */
  PROTO_CMD_ACQUITTER,        /* 0x03 : oublier jusqu'à un index inclus */
  PROTO_CMD_INTERVALLE,       /* 0x04 */
  PROTO_CMD_ETALONNAGE,       /* 0x05 */
  PROTO_CMD_SEUILS_T,         /* 0x06 */
  PROTO_CMD_REVEIL,           /* 0x07 */
  PROTO_CMD_EMPLACEMENT,      /* 0x08 */
  PROTO_CMD_SEUILS_HR         /* 0x09 */
} ProtoTypeCommande;

typedef struct {
  ProtoTypeCommande type;
  uint32_t reference;   /* 0x01 */
  uint16_t index;       /* 0x02, 0x03 */
  uint16_t minutes;     /* 0x04 */
  int16_t  etalonnage;  /* 0x05 */
  int16_t  seuil_min;   /* 0x06 */
  int16_t  seuil_max;   /* 0x06 */
  uint16_t hr_min;      /* 0x09 */
  uint16_t hr_max;      /* 0x09 */
} ProtoCommande;

/* ============ Fonctions ============ */

/*  Écrit la trame d'annonce. `sortie` doit faire PROTO_TAILLE_ANNONCE.
 *  Rend le nombre d'octets écrits. */
size_t proto_ecrire_annonce(uint8_t* sortie, const ProtoEtat* etat);

/*  Écrit la caractéristique d'état. `sortie` doit faire
 *  PROTO_TAILLE_ETAT. Rend le nombre d'octets écrits. */
size_t proto_ecrire_etat(uint8_t* sortie, const ProtoEtat* etat);

/*  Combien de relevés tiennent dans un paquet, selon le MTU négocié.
 *
 *  Le plancher est à UN, pas à deux : une pile BLE qui négocie 23 octets
 *  n'en laisse que 16 utiles, soit un seul relevé de dix octets. Forcer
 *  deux ferait déborder la trame — et une trame qui déborde est une trame
 *  tronquée, donc un relevé faux. */
uint16_t proto_releves_par_paquet(uint16_t mtu);

/*  Écrit un paquet d'historique : en-tête (index, nombre) puis les
 *  relevés. N'écrit jamais plus que `taille_max` ni plus que le MTU ne
 *  permet. Rend le nombre d'octets écrits, et pose dans `*ecrits` le
 *  nombre de relevés réellement inclus. */
size_t proto_ecrire_historique(uint8_t* sortie, size_t taille_max,
                               uint16_t index_depart,
                               const ProtoReleve* releves, uint16_t combien,
                               uint16_t mtu, uint16_t* ecrits);

/*  Lit une commande. Rend 1 si elle est comprise et complète, 0 sinon —
 *  auquel cas rien ne doit être appliqué. */
int proto_lire_commande(const uint8_t* donnees, size_t taille,
                        ProtoCommande* sortie);

#endif /* PROTOCOLE_HACCP_H */
