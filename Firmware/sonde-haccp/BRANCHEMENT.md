# Sonde HACCP — montage et mise en route

## Câblage

| DS18B20 | ESP32 |
|---|---|
| VDD (rouge) | 3V3 |
| GND (noir) | GND |
| DQ (jaune) | GPIO 4, **plus une résistance de 4,7 kΩ entre DQ et 3V3** |

La résistance de tirage n'est pas facultative : sans elle le bus flotte et le
capteur renvoie 85,00 °C ou −127 °C de façon intermittente. C'est la cause
numéro un des mesures aberrantes.

Bouton d'appairage : GPIO 0 vers GND (le bouton BOOT des cartes de
développement convient tel quel).

Mesure de batterie, facultative : pont diviseur 1:2 (deux résistances de
100 kΩ) entre le + de la cellule et GPIO 35. Si rien n'est câblé, mettre
`BROCHE_BATTERIE` à 255 et l'app affichera « — ».

## Pose dans l'enceinte

**La sonde se place dans un flacon de glycol, jamais à l'air libre.**

À l'air libre, chaque ouverture de porte fait monter la mesure de plusieurs
degrés en quelques secondes et déclenche une fausse alerte. Dans un flacon de
30 à 50 ml de glycol — ou à défaut de glycérine de pharmacie — la sonde suit
l'inertie des denrées, c'est-à-dire la seule température qui intéresse la
réglementation.

Un flacon posé au milieu de l'enceinte, à mi-hauteur, pas contre la paroi du
fond ni devant la soufflerie.

## Précision, et sa limite

Le DS18B20 est donné à ±0,5 °C entre −10 et +85 °C. En dessous, la tolérance
monte jusqu'à ±2 °C : pour un congélateur à −18 °C, c'est insuffisant pour
être opposable.

Deux parades :

1. **Le décalage de correction**, réglé depuis l'app contre un thermomètre
   étalonné. C'est aussi la vérification périodique qu'exige la
   réglementation : à refaire au moins une fois par an, et l'app le rappelle.
2. **Une Pt1000** pour le négatif, qui tient ±0,3 °C jusqu'à −50 °C. Le
   micrologiciel devra alors lire un convertisseur MAX31865 au lieu du bus
   OneWire ; le reste — tampon, diffusion, appairage — ne change pas.

## Premier démarrage

1. Téléverser le croquis (carte : ESP32 Dev Module).
2. Changer `NUMERO_SERIE` et `NOM_SONDE` pour chaque exemplaire fabriqué.
3. Appuyer sur le bouton : la sonde reste joignable deux minutes.
4. Dans l'app : Températures → Associer une sonde.

## Autonomie

Sur une cellule 18650 de 3000 mAh, période de cinq minutes :

| Mesure | 1,1 s |
| Diffusion BLE | 3,0 s |
| **Éveil par cycle** | **4,1 s sur 300, soit 1,4 %** |
| Moyenne | ≈ 1,1 mA |
| **Autonomie** | **≈ 110 jours**, une quinzaine de moins avec le Wi-Fi horaire |

La période est le seul réglage qui compte : passer à une minute divise
l'autonomie par cinq. Cinq minutes suffisent largement pour une chambre
froide, dont l'inertie se compte en dizaines de minutes.
