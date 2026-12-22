# Sonde nRF54 — le croquis Arduino

## Pourquoi ce dossier existe à côté de `sonde-nrf54`

Les XIAO nRF54LM20A se flashent depuis l'**IDE Arduino**, avec la
bibliothèque **Bluefruit**. C'est l'outillage déjà en place, et le
nRF Connect SDK n'apporte rien ici : lourd à installer, sans bénéfice.

Le dossier `sonde-nrf54` garde la version Zephyr, pour le jour où elle
servira. **Les deux partagent `protocole.c` au bit près** — c'est le seul
fichier qui doit rester identique, et il est vérifié à part.

## Ce que ce palier fait

Il annonce, correctement. Rien d'autre : pas de GATT, pas de veille, pas
de capteur.

Le but est une seule ligne dans la trace de la passerelle :

```
vue HACCP-SIM-xxxx, 1 relevés en attente, -xx dBm
```

au lieu de « aucune sonde entendue ». Tant qu'elle n'apparaît pas, écrire
le GATT ne sert à rien.

## Pourquoi le croquis de simulation précédent était écarté

Le filtre de `passerelle.ino` applique quatre critères. `LMC-SIM-01` en
ratait quatre sur quatre :

| Critère | `LMC-SIM-01` | Ce palier |
|---|---|---|
| UUID de service | absent | `e9ea0001-…` posé |
| Type de donnée | `0x16` (service) | `0xFF` (constructeur) |
| Longueur | 8 octets | 11 octets |
| Identifiant fabricant | absent | `FFFF` |

## Le budget des 31 octets

Une annonce tient dans 31 octets, la réponse au scan dans 31 autres.
Tout ne rentre pas du même côté :

```
annonce      : drapeaux 3 + UUID 18     = 21 / 31
réponse scan : constructeur 13 + nom 16 = 29 / 31
```

Les trois champs dans l'annonce feraient **34 octets** : la pile refuse,
et la carte reste muette sans rien dire. La passerelle fait un balayage
actif, elle reçoit les deux trames et les réunit avant de filtrer.

## Cette carte n'est pas une sonde

La température publiée est **tirée au hasard**. Aucun capteur n'est
branché.

D'où le nom `HACCP-SIM-…` : le préfixe traverse la passerelle, le serveur
et l'application, et un relevé simulé ne peut pas se faire passer pour
une mesure. Compiler avec `SONDE_SIMULEE` à 0 **arrête la compilation**
tant qu'aucun capteur réel n'est écrit : il n'existe pas de version
« presque vraie » de ce croquis.

## Comment flasher

1. Ouvrir `sonde-nrf54-arduino.ino` dans l'IDE Arduino.
2. Choisir la carte XIAO nRF54LM20A.
3. Téléverser.
4. Ouvrir le moniteur série à 115200 : la carte annonce son nom et
   rappelle ce que la passerelle doit afficher.

`protocole.c` et `protocole.h` sont dans le dossier du croquis : l'IDE
les compile tout seul, rien à installer.

## Ce qui reste à écrire

| Palier | Contenu | État |
|---|---|---|
| 1 | L'annonce reconnue par la passerelle | ce croquis |
| 2 | Les trois caractéristiques GATT : état, historique, commande | à faire |
| 3 | Le capteur DS18B20 et la veille profonde | à faire |

Sans le palier 2, la passerelle voit la carte mais ne peut ni lire ses
relevés ni les acquitter.

## Avertissement

Ce croquis **n'a jamais été compilé** : il n'y a pas de chaîne Arduino
nRF54 dans l'environnement où il a été écrit. Attendez-vous à corriger un
nom de constante au premier téléversement. La logique de protocole, elle,
est éprouvée à part — `make` dans `sonde-nrf54` lance 70 vérifications
sur un ordinateur de bureau.
