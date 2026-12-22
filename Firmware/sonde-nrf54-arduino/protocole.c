/*
 *  protocole.c — l'écriture et la lecture des trames.
 *
 *  Tout est petit-boutiste, comme le reste du protocole, et écrit octet
 *  par octet plutôt que par memcpy d'une structure : une structure se
 *  fait aligner et rembourrer par le compilateur, et le rembourrage ne
 *  se voit pas à la relecture du code. Ici, ce qu'on lit est ce qui part
 *  sur la radio.
 */

#include "protocole.h"

/* ============ Petit-boutiste, à la main ============ */

static void ecrire_u16(uint8_t* p, uint16_t v) {
  p[0] = (uint8_t)(v & 0xFF);
  p[1] = (uint8_t)((v >> 8) & 0xFF);
}

static void ecrire_u32(uint8_t* p, uint32_t v) {
  p[0] = (uint8_t)( v        & 0xFF);
  p[1] = (uint8_t)((v >>  8) & 0xFF);
  p[2] = (uint8_t)((v >> 16) & 0xFF);
  p[3] = (uint8_t)((v >> 24) & 0xFF);
}

static uint16_t lire_u16(const uint8_t* p) {
  return (uint16_t)(p[0] | ((uint16_t)p[1] << 8));
}

static uint32_t lire_u32(const uint8_t* p) {
  return (uint32_t)p[0]
       | ((uint32_t)p[1] <<  8)
       | ((uint32_t)p[2] << 16)
       | ((uint32_t)p[3] << 24);
}

/*  Une température signée part sur la radio comme seize bits bruts.
 *
 *  Le cast par uint16_t est explicite et voulu : sur toute machine en
 *  complément à deux — c'est-à-dire toutes celles qui nous concernent —
 *  -1825 devient 0xF8DF, et le lecteur qui relit en int16_t retrouve
 *  -1825. Passer par un int16_t directement laisserait le décalage à
 *  droite d'un négatif à l'appréciation du compilateur. */
static void ecrire_i16(uint8_t* p, int16_t v) {
  ecrire_u16(p, (uint16_t)v);
}

static int16_t lire_i16(const uint8_t* p) {
  return (int16_t)lire_u16(p);
}

/* ============ L'annonce ============ */

size_t proto_ecrire_annonce(uint8_t* sortie, const ProtoEtat* etat) {
  if (!sortie || !etat) return 0;

  ecrire_u16(sortie + 0, PROTO_FABRICANT);
  sortie[2] = PROTO_VERSION;
  ecrire_i16(sortie + 3, etat->temperature);
  sortie[5] = etat->pile_pct;
  ecrire_u16(sortie + 6, etat->attente);
  sortie[8] = etat->drapeaux;
  ecrire_u16(sortie + 9, etat->humidite);

  return PROTO_TAILLE_ANNONCE;
}

/* ============ L'état ============ */

size_t proto_ecrire_etat(uint8_t* sortie, const ProtoEtat* etat) {
  if (!sortie || !etat) return 0;

  sortie[0] = PROTO_VERSION;
  sortie[1] = etat->drapeaux;
  ecrire_u16(sortie + 2, etat->pile_mv);
  sortie[4] = etat->pile_pct;
  sortie[5] = etat->intervalle_min;
  ecrire_i16(sortie + 6, etat->temperature);
  ecrire_u16(sortie + 8, etat->attente);
  ecrire_u32(sortie + 10, etat->tics);
  ecrire_u32(sortie + 14, etat->reference);
  ecrire_i16(sortie + 18, etat->etalonnage);
  ecrire_u16(sortie + 20, etat->humidite);

  return PROTO_TAILLE_ETAT;
}

/* ============ L'historique ============ */

uint16_t proto_releves_par_paquet(uint16_t mtu) {
  /*  3 octets d'en-tête ATT, 4 d'en-tête d'historique. En deçà de 30, le
   *  calcul ne laisse plus la place d'un relevé : on en force un, quitte
   *  à ce que la pile fragmente. Mieux vaut un relevé lent qu'un relevé
   *  tronqué. */
  if (mtu <= 30) return 1;

  uint16_t tiennent = (uint16_t)((mtu - 3 - PROTO_TAILLE_ENTETE_HIS)
                                 / PROTO_TAILLE_RELEVE);
  if (tiennent < 1) return 1;
  if (tiennent > PROTO_RELEVES_MAX_PAQUET) return PROTO_RELEVES_MAX_PAQUET;
  return tiennent;
}

size_t proto_ecrire_historique(uint8_t* sortie, size_t taille_max,
                               uint16_t index_depart,
                               const ProtoReleve* releves, uint16_t combien,
                               uint16_t mtu, uint16_t* ecrits) {
  if (ecrits) *ecrits = 0;
  if (!sortie || !releves) return 0;
  if (taille_max < PROTO_TAILLE_ENTETE_HIS) return 0;

  uint16_t plafond = proto_releves_par_paquet(mtu);
  if (combien > plafond) combien = plafond;

  /*  Et la taille du tampon qu'on nous donne, qui peut être plus petite
   *  que ce que le MTU autorise. */
  size_t place = (taille_max - PROTO_TAILLE_ENTETE_HIS) / PROTO_TAILLE_RELEVE;
  if (combien > place) combien = (uint16_t)place;

  ecrire_u16(sortie + 0, index_depart);
  ecrire_u16(sortie + 2, combien);

  uint8_t* p = sortie + PROTO_TAILLE_ENTETE_HIS;
  for (uint16_t i = 0; i < combien; i++) {
    ecrire_u32(p + 0, releves[i].tics);
    ecrire_i16(p + 4, releves[i].temperature);
    p[6] = releves[i].pile_pct;
    p[7] = releves[i].drapeaux;
    ecrire_u16(p + 8, releves[i].humidite);
    p += PROTO_TAILLE_RELEVE;
  }

  if (ecrits) *ecrits = combien;
  return PROTO_TAILLE_ENTETE_HIS + (size_t)combien * PROTO_TAILLE_RELEVE;
}

/* ============ Les commandes ============ */

int proto_lire_commande(const uint8_t* donnees, size_t taille,
                        ProtoCommande* sortie) {
  if (!donnees || !sortie || taille < 1) return 0;

  /*  Tout remettre à zéro : un champ laissé au hasard de la pile serait
   *  appliqué comme un réglage. */
  for (size_t i = 0; i < sizeof(*sortie); i++) ((uint8_t*)sortie)[i] = 0;
  sortie->type = PROTO_CMD_INCONNUE;

  switch (donnees[0]) {
    case 0x01:
      if (taille < 5) return 0;
      sortie->type = PROTO_CMD_HORLOGE;
      sortie->reference = lire_u32(donnees + 1);
      return 1;

    case 0x02:
      if (taille < 3) return 0;
      sortie->type = PROTO_CMD_DEVERSER;
      sortie->index = lire_u16(donnees + 1);
      return 1;

    case 0x03:
      if (taille < 3) return 0;
      sortie->type = PROTO_CMD_ACQUITTER;
      sortie->index = lire_u16(donnees + 1);
      return 1;

    case 0x04:
      if (taille < 3) return 0;
      sortie->type = PROTO_CMD_INTERVALLE;
      sortie->minutes = lire_u16(donnees + 1);
      return 1;

    case 0x05:
      if (taille < 3) return 0;
      sortie->type = PROTO_CMD_ETALONNAGE;
      sortie->etalonnage = lire_i16(donnees + 1);
      return 1;

    case 0x06:
      if (taille < 5) return 0;
      sortie->type = PROTO_CMD_SEUILS_T;
      sortie->seuil_min = lire_i16(donnees + 1);
      sortie->seuil_max = lire_i16(donnees + 3);
      return 1;

    case 0x07:
      sortie->type = PROTO_CMD_REVEIL;
      return 1;

    case 0x08:
      sortie->type = PROTO_CMD_EMPLACEMENT;
      return 1;

    case 0x09:
      if (taille < 5) return 0;
      sortie->type = PROTO_CMD_SEUILS_HR;
      sortie->hr_min = lire_u16(donnees + 1);
      sortie->hr_max = lire_u16(donnees + 3);
      return 1;

    default:
      return 0;
  }
}
