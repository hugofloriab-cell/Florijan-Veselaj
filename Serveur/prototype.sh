#!/bin/bash
#  Démarre le relais HACCP Pocket sur le Mac, pour le développement.
#
#  Une seule commande :   bash prototype.sh
#
#  Ce qu'il fait : remplit la base de démonstration si elle est vide,
#  démarre le serveur en clair sur le réseau local, et affiche l'adresse
#  à mettre dans l'app.
#
#  JAMAIS CHEZ UN CLIENT. Ce mode n'a pas de chiffrement : le serveur
#  l'annonce lui-même à chaque démarrage. Chez un vrai client, il faut
#  un certificat, et le serveur refuse de démarrer sans.

set -e
cd "$(dirname "$0")"

JETON="${JETONS#*:}"
JETON="${JETON:-jeton-prototype}"
export JETONS="essai:$JETON"
export HTTP_EN_CLAIR="je-sais"
export PORT="${PORT:-8080}"
export BASE="${BASE:-./haccp.sqlite}"

if [ ! -f "$BASE" ]; then
  echo "Base absente : on la remplit de données de démonstration."
  node amorcer-demo.js
  echo
fi

#  L'adresse à donner à l'app.
#
#  On affiche le nom Bonjour du Mac AVANT son adresse IP, et c'est
#  volontaire : l'IP de ce Mac a changé six fois en deux semaines
#  (.23, .138, .168, 172.20.10.2…), et chaque changement a coûté un
#  reflashage de la passerelle. Le nom .local, lui, suit la machine.
NOM="$(scutil --get LocalHostName 2>/dev/null).local"
IP="$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null)"

echo "┌──────────────────────────────────────────────"
echo "│  À METTRE DANS L'APP ET DANS config.h"
echo "│"
echo "│    http://$NOM:$PORT        ← préférer celle-ci"
[ -n "$IP" ] && \
echo "│    http://$IP:$PORT"
echo "│"
echo "│  Jeton : $JETON"
echo "│"
echo "│  Le nom .local suit le Mac quand son adresse change."
echo "│  L'iPhone doit être sur le même Wi-Fi."
echo "└──────────────────────────────────────────────"
echo

exec node serveur.js
