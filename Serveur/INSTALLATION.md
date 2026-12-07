# Installer le relais

Une heure, une fois. Ensuite la machine ne demande plus rien.

## 1. La machine

Un VPS à 5 € par mois suffit largement : 1 processeur, 2 Go de mémoire.
**Prenez-le en France** — Scaleway à Paris, OVH à Gravelines, Hetzner n'a pas
de région française. Ce n'est pas du patriotisme : vos clients sont des
restaurants français, et le jour où l'un d'eux vous demandera où sont ses
données, « chez Scaleway à Paris » est une réponse, « quelque part » n'en est
pas une.

Debian 12 ou Ubuntu 24.04, au choix.

## 2. Node et le code

```bash
curl -fsSL https://deb.nodesource.com/setup_22.x | sudo -E bash -
sudo apt-get install -y nodejs git
sudo mkdir -p /opt/haccp && sudo chown $USER /opt/haccp
cd /opt/haccp
# copiez-y serveur.js et package.json
npm install --omit=dev
```

## 3. Un jeton par restaurant

```bash
openssl rand -hex 24
```

Gardez-les dans un gestionnaire de mots de passe. Ils ne doivent jamais
apparaître dans un fichier versionné — c'est pour ça qu'ils passent par une
variable d'environnement et pas par le code.

## 4. Le service

`/etc/systemd/system/haccp.service` :

```ini
[Unit]
Description=Relais HACCP Pocket
After=network.target

[Service]
Type=simple
User=haccp
WorkingDirectory=/opt/haccp
Environment=PORT=8080
Environment=BASE=/var/lib/haccp/haccp.sqlite
Environment=JETONS=comptoir-du-midi:LE_JETON_ICI,ibis-sisteron:UN_AUTRE
ExecStart=/usr/bin/node serveur.js
Restart=always
RestartSec=5

# Le service n'a besoin de rien d'autre que sa base.
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=/var/lib/haccp

[Install]
WantedBy=multi-user.target
```

```bash
sudo useradd -r -s /usr/sbin/nologin haccp
sudo mkdir -p /var/lib/haccp && sudo chown haccp /var/lib/haccp
sudo systemctl enable --now haccp
sudo systemctl status haccp
```

## 5. HTTPS

**Obligatoire, pas optionnel.** En clair, le jeton d'un restaurant circule en
clair sur le Wi-Fi de la cuisine, et n'importe qui à portée peut écrire de
faux relevés dans son registre réglementaire.

Caddy s'en charge tout seul, certificat compris :

```bash
sudo apt-get install -y caddy
```

`/etc/caddy/Caddyfile` :

```
sondes.votredomaine.fr {
    reverse_proxy localhost:8080
}
```

```bash
sudo systemctl reload caddy
```

Il obtient et renouvelle le certificat sans rien demander.

## 6. Vérifier

```bash
curl https://sondes.votredomaine.fr/v1/sante
# {"etat":"ok","heure":"..."}

curl -H "Authorization: Bearer LE_JETON" https://sondes.votredomaine.fr/v1/sondes
# {"sondes":[]}
```

## 7. Sauvegarder

Toute la base est un fichier. Une ligne dans `crontab -e` :

```
30 3 * * * sqlite3 /var/lib/haccp/haccp.sqlite ".backup '/var/backups/haccp-$(date +\%u).sqlite'"
```

Sept fichiers qui tournent sur la semaine. `.backup` et non `cp` : copier le
fichier pendant une écriture donne une base corrompue, la commande `.backup`
prend un instantané cohérent.

Et sortez-les de la machine — un VPS qui meurt emporte ses sauvegardes.
`rclone` vers un stockage objet, ou un simple `scp` depuis chez vous.

**C'est un registre réglementaire : il doit tenir cinq ans.** Une sauvegarde
qu'on n'a jamais restaurée n'est pas une sauvegarde ; essayez-en une
restauration avant de mettre le premier client en service.

## Les routes

| Méthode | Route | Qui |
|---|---|---|
| `GET` | `/v1/sante` | n'importe qui, pour la supervision |
| `POST` | `/v1/releves` | la passerelle pousse |
| `GET` | `/v1/releves?depuis=&sonde=&limite=` | l'application lit |
| `GET` | `/v1/sondes` | l'état courant de chaque sonde |

Toutes sauf `/v1/sante` exigent `Authorization: Bearer <jeton>`.

### Ce que pousse la passerelle

```json
{
  "passerelle": "PASS-01",
  "sondes": [{
    "sonde": "HACCP-C456",
    "releves": [
      { "mesure_a": "2026-12-07T22:00:00Z", "centi": 340,
        "humidite": 8150, "pile": 86, "drapeaux": 0 }
    ]
  }]
}
```

`centi` et `humidite` valent `null` quand le capteur est muet — jamais 0, qui
est une température parfaitement plausible.

**La passerelle n'acquitte ses sondes qu'après un 200.** C'est ce qui fait
que couper le courant à n'importe quel moment ne perd rien : au pire un lot
arrive deux fois, et le doublon est écarté par la clé unique.
