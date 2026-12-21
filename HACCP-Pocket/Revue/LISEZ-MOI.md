# De quoi relire HACCP Pocket

Deux ensembles, de tailles très différentes. Ne les abordez pas de la
même façon.

| | fichiers | lignes |
|---|---|---|
| **1-temperature** — sonde, passerelle, serveur | 6 | 3 123 |
| **2-application** — l'app iOS | 154 | 47 767 |

Le premier se relit en une soirée, en entier. Le second, non : à ce
volume, une relecture à plat ne trouve rien. Il faut viser.

---

## 1 — La chaîne de température

Lisez dans cet ordre, c'est le trajet d'un relevé.

**`Docs/PROTOCOLE-BLE-v2.md`** (224 lignes) — le contrat entre la sonde
et tout le reste. Commencez par là : sans lui, le code ci-dessous est
illisible. Il décrit chaque octet.

**`Firmware/sonde-haccp/sonde-haccp.ino`** (1 296) — la sonde. Ce qu'il
faut y vérifier :

- `enregistrer()` : ce qui entre dans le tampon de 512 relevés
- la commande `0x03` : un relevé n'est effacé **qu'après** acquittement
- la commande `0x01` : le réglage de l'horloge, et ce que vaut
  `rtcUnixRef`
- `horloge += (millis() / 1000) + secondes;` — correct en service,
  compte double en mode banc. À garder en tête.

**`Firmware/passerelle/passerelle.ino`** (1 043) — le ramasseur. Le
point qui compte est dans `traiter()` : l'acquittement n'est envoyé
qu'après un code HTTP 2xx. Si cette condition saute, des relevés
disparaissent sans trace.

**`Firmware/passerelle/config.h`** (97) — les réglages. Le fichier
versionné ne contient que des valeurs d'exemple ; le vôtre, avec vos
identifiants, reste sur votre Mac et ne doit jamais être poussé.

**`Serveur/serveur.js`** (377) — le relais. Deux choses à vérifier :
l'index `releve_unique` (site, sonde, date de mesure), qui absorbe les
renvois ; et `enregistrerLot`, dont la transaction garantit qu'un lot
passe en entier ou pas du tout.

**`Serveur/essai-local.py`** (86) — le récepteur d'établi. Il affiche et
oublie. Ne doit jamais tourner en production, et le dit lui-même.

### Les trois questions qui valent la relecture

1. **Un relevé peut-il disparaître ?** Suivez un relevé depuis
   `enregistrer()` jusqu'au `COMMIT` SQLite. À chaque étape, demandez
   qui le détient encore si l'étape suivante échoue.
2. **Une date peut-elle être fausse ?** Les dates sont reconstruites à
   partir d'un compteur de secondes. Cherchez les endroits où l'heure et
   les tics ne sont pas relevés au même instant.
3. **Un relevé peut-il être inventé ?** Le jeton de site voyage en clair
   tant que `VERIFIER_CERTIFICAT` vaut 0. Sur l'établi c'est sans
   conséquence ; en service, c'est la porte ouverte à de faux relevés
   dans un registre réglementaire.

---

## 2 — L'application

47 767 lignes. Voici par où entrer.

### Le cœur des sondes — 1 619 lignes, c'est là qu'est le risque

| | lignes | à vérifier |
|---|---|---|
| `Services/ProbeProtocol.swift` | 326 | le décodage des trames, miroir du protocole |
| `Services/ProbeBluetooth.swift` | 744 | la connexion, la reprise, les délais |
| `Services/ProbeRecorder.swift` | 263 | ce qui est écrit, ce qui ne l'est pas |
| `Services/ProbeAlerting.swift` | 286 | quand une alerte se déclenche et quand elle s'éteint |

L'humidité n'entre jamais dans `TemperatureReading` : elle est un
paramètre de fabrication, pas une donnée du registre. C'est délibéré et
c'est commenté.

### Les données

| | lignes |
|---|---|
| `Models/TemperatureReading.swift` | 150 |
| `Models/TemperatureProbe.swift` | 233 |
| `Models/Equipment.swift` | 258 |
| `App/SchemaVersions.swift` | 409 |

### L'intégrité du registre

`Services/IntegrityService.swift` (346) — c'est ce qui donne sa valeur
au registre devant un contrôle. À relire avec les trois questions
ci-dessus en tête.

### Le reste

- **Views** : 22 808 lignes sur 60 fichiers. De l'affichage. Un défaut
  s'y voit à l'usage, pas à la lecture.
- **Services** : 13 389 lignes. Les gros morceaux — `BackupService`
  (1 876), `AssistantConversation` (1 481) — sont des chantiers à part.
- **Models** : 8 004 lignes, surtout des descriptions réglementaires.

---

## Ce que je relirais en premier, à votre place

Pas le code. **Le journal du serveur après une nuit entière.** Un relevé
toutes les 30 minutes, daté juste, sans trou et sans doublon : c'est la
seule preuve que la chaîne tient. Le code peut être beau et la chaîne
fausse ; l'inverse n'arrive pas.
