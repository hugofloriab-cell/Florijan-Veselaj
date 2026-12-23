# Compiler le firmware depuis une session infonuagique

Vérifié le 23 décembre 2026, dans une session Claude Code infonuagique.
Les deux croquis compilent : passerelle 1 864 627 octets (94 %),
sonde 1 111 475 octets (56 %).

## Pourquoi

Sans chaîne de compilation, le firmware part chez Florijan non vérifié : une
erreur de syntaxe lui coûte deux minutes de téléversement et un aller-retour.
C'est arrivé deux fois le 22 décembre. Avec ces étapes, l'erreur est trouvée
ici, en quarante secondes.

Ce n'est PAS dans le script d'amorçage de l'environnement, et c'est voulu :
la chaîne pèse 7,8 Go et met plusieurs minutes à s'installer. On ne la pose
que dans une session qui touche au firmware.

## 1. Autoriser les hôtes

Le pare-feu de la session bloque les téléchargements par défaut
(`HTTP 403`). Quatre hôtes sont nécessaires :

    downloads.arduino.cc        le binaire arduino-cli et son index
    espressif.github.io         l'index des cartes ESP32
    dl.espressif.com            les chaînes de compilation
    objects.githubusercontent.com   les archives du cœur ESP32

Dans une session Claude Code, cela se demande avec l'outil
`update_environment` (`add_allowed_hosts`), et l'utilisateur approuve.
Ailleurs, c'est au réglage réseau de l'environnement.

## 2. Installer arduino-cli

    mkdir -p ~/outils/bin && cd ~/outils
    curl -fsSL -o cli.tgz \
      https://downloads.arduino.cc/arduino-cli/arduino-cli_latest_Linux_64bit.tar.gz
    tar xzf cli.tgz -C bin arduino-cli
    export PATH="$HOME/outils/bin:$PATH"
    arduino-cli version

## 3. Le point qui fait perdre une heure : le mandataire

La sortie HTTPS passe par un mandataire local. `curl` le suit tout seul,
**arduino-cli non** : il fait sa propre résolution DNS et échoue avec

    dial tcp: lookup downloads.arduino.cc ... no such host

Il faut le lui dire explicitement, et lui donner le certificat du mandataire :

    arduino-cli config init --overwrite
    arduino-cli config set network.proxy http://127.0.0.1:44413
    export SSL_CERT_FILE=/root/.ccr/ca-bundle.crt

Le port du mandataire se lit dans `$HTTPS_PROXY` : ne le recopiez pas
d'ici, il change d'une session à l'autre.

## 4. Installer le cœur ESP32 et les bibliothèques

Même version que sur le Mac de Florijan, pour que les binaires concordent :

    arduino-cli config add board_manager.additional_urls \
      https://espressif.github.io/arduino-esp32/package_esp32_index.json
    arduino-cli core update-index
    arduino-cli core install esp32:esp32@3.3.12
    arduino-cli lib install "OneWire@2.3.8" "DallasTemperature@3.9.0"

Comptez trois à cinq minutes.

## 5. Compiler

Le dossier du croquis doit porter le nom du `.ino`, sinon arduino-cli
refuse de l'ouvrir. Et chaque croquis a besoin de son `config.h`, qui
n'est jamais versionné : copiez le `config.h.example` d'à côté.

    # passerelle
    mkdir -p /tmp/essai/passerelle && cd /tmp/essai/passerelle
    cp .../Firmware/passerelle/passerelle.ino .
    cp .../Firmware/passerelle/config.h.example config.h
    arduino-cli compile -b esp32:esp32:esp32:PartitionScheme=min_spiffs .

    # sonde
    mkdir -p /tmp/essai/sonde-haccp && cd /tmp/essai/sonde-haccp
    cp .../Firmware/sonde-haccp/sonde-haccp.ino .
    cp .../Firmware/sonde-haccp/config.h.example config.h
    arduino-cli compile -b esp32:esp32:esp32:PartitionScheme=min_spiffs .

`PartitionScheme=min_spiffs` n'est pas facultatif : la passerelle occupe
94 % de l'espace programme et ne tient pas dans le découpage par défaut.

## Ce que cela ne remplace pas

Compiler prouve que le code est correct pour le compilateur. Cela ne dit
rien du comportement sur la carte : ni le Wi-Fi, ni le Bluetooth, ni la
veille, ni l'alimentation. Le matériel reste chez Florijan, et c'est lui
qui téléverse.
