/* config.h — réglages de la passerelle.
 *
 * Une passerelle par restaurant. C'est le seul fichier à modifier.
 */
#pragma once

/* ---------- Identité ---------- */

/* Apparaît dans le serveur à côté de chaque relevé : utile le jour où un
   site en compte deux et qu'on cherche laquelle a cessé de parler. */
#define NOM_PASSERELLE "PASS-01"

/* ---------- Réseau ---------- */

#define WIFI_SSID "Freebox-XXXXXX"
#define WIFI_MDP  "a-remplir"

/* ---------- Serveur ---------- */

/* Sur l'établi : l'adresse de votre Mac, en http.
   En service : votre domaine, en https — voir « Le certificat » plus bas. */
#define SERVEUR_URL "http://192.168.1.20:8080/v1/releves"

/* Le jeton du site. Un par restaurant, jamais dans un dépôt public. */
#define SERVEUR_JETON "jeton-etabli-123456"

/* ---------- Cadence ---------- */

/* Durée d'un balayage Bluetooth, en secondes. La passerelle est au secteur :
   elle peut écouter en continu, mais un balayage borné laisse le temps de
   traiter les sondes trouvées avant de recommencer.

   Court, et c'est voulu : une sonde sur pile n'écoute que quelques
   secondes après son réveil. Balayer dix secondes puis rappeler, c'est
   souvent rappeler quelqu'un qui est déjà reparti. */
#define DUREE_BALAYAGE_S 4

/* Pause entre deux tours, en secondes. Une sonde en mode normal annonce
   toutes les trente minutes ; inutile de tourner plus vite qu'elle. */
#define PAUSE_ENTRE_TOURS_S 5

/* Nombre maximal de relevés envoyés en une fois.
   512 relevés en JSON feraient 50 Ko, et l'ESP32 n'a pas la mémoire pour
   les tenir en même temps que les piles BLE et Wi-Fi. Ce qui dépasse
   attendra le tour suivant : la sonde ne les efface qu'une fois acquittés. */
#define RELEVES_PAR_ENVOI 60

/* ---------- Le certificat ---------- */

/* 0 : on ne vérifie pas le certificat du serveur. Acceptable sur l'établi,
      en http, ou sur un réseau dont on est sûr.

   1 : on vérifie contre la racine de Let's Encrypt, incluse plus bas.

   Ce que ça change vraiment : sans vérification, quelqu'un sur le réseau
   peut se faire passer pour le serveur et récupérer le jeton du site —
   donc écrire ensuite de faux relevés dans un registre réglementaire.
   Mettez 1 dès que vous quittez l'établi. */
#define VERIFIER_CERTIFICAT 0

/* ISRG Root X1 — la racine de Let's Encrypt, valable jusqu'en 2035. */
#define CERTIFICAT_RACINE \
"-----BEGIN CERTIFICATE-----\n" \
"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\n" \
"-----END CERTIFICATE-----\n"

/* ---------- Mise au point ---------- */

#define TRACE 1
