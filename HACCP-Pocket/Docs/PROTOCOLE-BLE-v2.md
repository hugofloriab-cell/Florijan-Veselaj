# Protocole BLE v2 — ajout de l'humidité

Extension du protocole de `sonde-haccp`. **Purement additive** : une sonde v1
et une sonde v2 cohabitent sans que l'application ait à choisir, et une sonde
v1 n'a pas à être reflashée.

L'application ne lit jamais la version pour décider comment décoder : elle
déduit le format de la **longueur** de ce qu'elle reçoit. C'est volontaire —
un champ de version se désynchronise du jour où quelqu'un oublie de
l'incrémenter, une longueur jamais.

---

## 1. Ce qui change, en une ligne

Trois trames gagnent deux octets d'humidité en fin de structure. Rien ne
bouge avant. Une commande s'ajoute pour les seuils.

---

## 2. Unité et valeur d'absence

L'humidité relative circule en **centièmes de pour-cent**, entier non signé :
`6350` = 63,50 % HR. Même logique que la température, pour la même raison —
aucun flottant dans les trames.

**`0xFFFF` (65535) signifie « pas de mesure »** : capteur absent, muet, ou
lecture incohérente. La plage utile s'arrête à 10000, la valeur ne peut donc
jamais être confondue avec une mesure réelle.

C'est l'équivalent de `TEMPERATURE_INVALIDE` pour l'humidité, et il obéit à
la même règle : un client qui l'oublie affichera une étuve à 655,35 % HR.

```c
#define HUMIDITE_INVALIDE ((uint16_t)0xFFFF)
```

---

## 3. Trame d'annonce — données constructeur

Petit-boutiste, comme tout le reste. Identifiant constructeur `0xFFFF` en
tête, puis :

| Octet | v1 | v2 | Contenu |
|---|---|---|---|
| 0 | ✓ | ✓ | version du protocole (`1` ou `2`) |
| 1–2 | ✓ | ✓ | température ×100, entier **signé** |
| 3 | ✓ | ✓ | pile en % |
| 4–5 | ✓ | ✓ | relevés en attente |
| 6 | ✓ | ✓ | drapeaux |
| 7–8 | — | ✓ | **humidité ×100, entier non signé** |

Charge utile : 7 octets en v1, 9 en v2. Avec l'identifiant constructeur et
l'UUID de service 128 bits, la trame reste sous les 31 octets.

```c
uint8_t brut[11];
ecrireU16(brut, 0xFFFF);
brut[2] = VERSION_PROTOCOLE;          /* 2 */
ecrireU16(brut + 3, (uint16_t)rtcDerniere);
brut[5] = rtcPile;
ecrireU16(brut + 6, rtcAttente);
brut[8] = rtcDrapeaux;
ecrireU16(brut + 9, rtcHumidite);     /* nouveau */
```

---

## 4. Caractéristique d'état `…0002`

20 octets en v1, **22 en v2** : l'humidité courante s'ajoute à la fin.

| Octet | Contenu |
|---|---|
| 0 | version |
| 1 | drapeaux |
| 2–3 | tension pile, mV |
| 4 | pile % |
| 5 | intervalle, minutes |
| 6–7 | dernière température ×100 |
| 8–9 | relevés en attente |
| 10–13 | tics |
| 14–17 | référence unix |
| 18–19 | décalage d'étalonnage ×100 |
| 20–21 | **dernière humidité ×100** |

---

## 5. Caractéristique d'historique `…0003`

En-tête inchangé : index de départ (2), nombre de relevés (2). Puis N
enregistrements de **8 octets en v1, 10 en v2**.

| Octet | v1 | v2 | Contenu |
|---|---|---|---|
| 0–3 | ✓ | ✓ | tics |
| 4–5 | ✓ | ✓ | température ×100 |
| 6 | ✓ | ✓ | pile % |
| 7 | ✓ | ✓ | drapeaux |
| 8–9 | — | ✓ | **humidité ×100** |

L'application calcule le pas par `(longueur − 4) / nombre`. Elle n'a donc
rien à savoir de la version, et un futur v3 à 12 octets passera sans
modification.

**Le nombre de relevés par paquet baisse** : à MTU 517, `(517 − 3 − 4) / 10`
= 51, plafonné à 20 comme aujourd'hui. Rien à changer. Mais sur une pile BLE
qui négocie un MTU de 23, on tombe à 1 relevé par paquet : garder le
plancher à 2 ferait déborder la trame. À corriger dans `deverserHistorique` :

```c
uint16_t parPaquet = (mtu > 30) ? (uint16_t)((mtu - 3 - 4) / TAILLE_RELEVE) : 1;
```

Et le tampon : 512 relevés × 10 octets = 5 Ko de mémoire RTC, contre 4 avant.
La mémoire RTC de l'ESP32 fait 8 Ko et le reste du programme en occupe une
petite part — ça passe, mais sans marge pour un troisième capteur. Au-delà,
il faudra descendre `CAPACITE_TAMPON` à 400, soit toujours huit jours à
trente minutes.

---

## 6. Drapeaux

Deux bits libres sont pris :

| Bit | Nom | Sens |
|---|---|---|
| 0x01 | HORLOGE_OK | inchangé |
| 0x02 | ALERTE_T | inchangé |
| 0x04 | PILE_FAIBLE | inchangé |
| 0x08 | TAMPON_PLEIN | inchangé |
| 0x10 | CAPTEUR_HS | capteur de **température** muet |
| 0x20 | REVEIL_MANUEL | inchangé |
| 0x40 | **HYGRO_HS** | capteur d'**humidité** muet |
| 0x80 | **ALERTE_HR** | humidité hors des seuils |

---

## 7. Commande d'écriture `…0004`

Une seule commande nouvelle, sur le modèle de la 0x06 :

| Code | Charge | Effet |
|---|---|---|
| 0x09 | min (2) + max (2), centi-% | seuils d'humidité |

```c
case 0x09:
  if (n >= 5) {
    rtcHrMin = lireU16(d + 1);
    rtcHrMax = lireU16(d + 3);
  }
  break;
```

---

## 8. Le capteur : SHT40, et pourquoi pas un DHT22

| | SHT40 / SHT41 | AHT20 | DHT22 |
|---|---|---|---|
| Précision HR | ±1,8 % | ±2 % | ±2 à 5 % |
| Veille | 0,08 µA | 0,25 µA | ~15 µA |
| Mesure | 8 ms | 80 ms | **2 s** |
| Bus | I²C | I²C | 1 fil propriétaire |

Le DHT22 est à écarter : deux secondes d'éveil par mesure, c'est plus que
tout le reste du cycle réuni, et sa dérive en milieu humide est connue. Le
SHT40 coûte deux euros de plus et ne se discute pas sur une sonde qui doit
tenir deux ans.

**Le DS18B20 reste.** Il ne fait pas double emploi avec la température du
SHT40 : étanche et déporté, il se plonge dans le flacon de glycol et donne la
température **du produit**, la seule qui engage la réglementation. Le SHT40,
lui, mesure l'**air** — ce qu'on veut dans une étuve de pousse, et ce qui ne
vaut rien dans une chambre froide où chaque ouverture de porte fait bondir
l'air sans que les denrées bougent.

Deux capteurs, deux grandeurs, deux usages.

### Condensation

Dans une chambre froide l'air est à plus de 90 % HR, et de la condensation
se dépose sur le capteur dès qu'on ouvre la porte. Le SHT40 embarque une
résistance chauffante prévue pour ça : l'activer quelques centaines de
millisecondes après chaque mesure au-dessus de 80 % HR suffit à le sécher.
Le surcoût est réel — une dizaine de milliampères pendant ce temps — mais il
ne se paie que dans les enceintes humides.

### Brochage proposé, ESP32 classique

| SHT40 | ESP32 | Remarque |
|---|---|---|
| VDD | 3V3 | |
| GND | GND | |
| SDA | GPIO 21 | tirage 4,7 kΩ vers 3V3 |
| SCL | GPIO 22 | tirage 4,7 kΩ vers 3V3 |

Les deux broches sont libres dans votre `config.h` actuel, et aucune n'est
une broche de strapping.

---

## 9. Ce que l'humidité n'est pas

Elle **n'entre pas au registre de températures**, et ce n'est pas un oubli.

Le registre est une pièce réglementaire : le règlement 852/2004 et l'arrêté
du 21 décembre 2009 imposent la maîtrise des températures, pas celle de
l'hygrométrie. Y verser des relevés d'humidité le rendrait plus long sans le
rendre plus solide, et brouillerait ce qu'un inspecteur vient y chercher.

L'humidité est donc traitée pour ce qu'elle est : un **paramètre de
fabrication**. Elle a sa courbe, ses seuils et ses alertes — une étuve qui
sèche ruine une pousse aussi sûrement qu'un four en panne — mais elle vit à
côté du registre, pas dedans.

La seule exception irait aux réserves sèches, où l'humidité touche à la
sécurité par les moisissures et les mycotoxines. Là encore, aucun texte ne
l'exige : si un jour elle doit entrer au registre, ce sera parce que le plan
de maîtrise sanitaire de l'établissement l'a décidé, et ça se règle enceinte
par enceinte.
