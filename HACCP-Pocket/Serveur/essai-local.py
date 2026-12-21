#!/usr/bin/env python3
"""essai-local.py — un relais d'essai, pour l'établi.

Le vrai relais, c'est `serveur.js` : Node, SQLite, cinq ans de registre.
Celui-ci ne garde rien et ne sert qu'à une chose — vérifier que la chaîne
sonde → passerelle → réseau fonctionne, sans rien installer.

    python3 essai-local.py

Il écoute sur le port 8080 et affiche chaque relevé reçu. Rien d'autre.

Il répond 200 comme le vrai, donc la passerelle acquittera ses sondes et
les relevés seront effacés. C'est voulu : c'est justement le comportement
qu'on veut voir marcher. Mais ne le laissez pas tourner en service, ou vous
effacerez un registre que personne ne garde.
"""

import json
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = 8080
JETON = "jeton-etabli-123456"

recus = 0


class Relais(BaseHTTPRequestHandler):

    def _repondre(self, code, charge):
        corps = json.dumps(charge).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(corps)))
        self.end_headers()
        self.wfile.write(corps)

    def do_GET(self):
        if self.path == "/v1/sante":
            return self._repondre(200, {"etat": "ok"})
        self._repondre(404, {"erreur": "route inconnue"})

    def do_POST(self):
        global recus

        entete = self.headers.get("Authorization", "")
        if entete != "Bearer " + JETON:
            print("  ⚠ jeton refusé :", entete[:40])
            return self._repondre(401, {"erreur": "jeton invalide"})

        taille = int(self.headers.get("Content-Length", 0))
        try:
            charge = json.loads(self.rfile.read(taille))
        except Exception as erreur:
            print("  ⚠ JSON illisible :", erreur)
            return self._repondre(400, {"erreur": "JSON illisible"})

        heure = datetime.now(timezone.utc).astimezone().strftime("%H:%M:%S")
        print(f"\n[{heure}] passerelle {charge.get('passerelle', '?')}")

        total = 0
        for lot in charge.get("sondes", []):
            releves = lot.get("releves", [])
            total += len(releves)
            print(f"  {lot.get('sonde')} — {len(releves)} relevés")
            for r in releves:
                centi = r.get("centi")
                hr = r.get("humidite")
                t = "capteur muet" if centi is None else f"{centi / 100:+.2f} °C"
                h = "" if hr is None else f"  {hr / 100:.0f} % HR"
                print(f"    {r.get('mesure_a')}  {t}{h}"
                      f"  pile {r.get('pile')} %  drapeaux {r.get('drapeaux')}")

        recus += total
        # `refuses` autant que `ecrits` : le relais d'essai doit parler le
        # même langage que le vrai serveur, sinon la passerelle acquitte à
        # l'aveugle sur l'établi et le correctif n'est jamais éprouvé.
        # Ce relais n'écarte aucun relevé : il n'en refuse donc jamais.
        print(f"  → 200, {total} acceptés ({recus} depuis le démarrage)")
        self._repondre(200, {"ecrits": total, "refuses": 0})

    def log_message(self, *_):
        pass          # la sortie par défaut noierait les relevés


if __name__ == "__main__":
    print(f"relais d'essai — port {PORT}")
    print(f"jeton attendu : {JETON}")
    print("Ctrl-C pour arrêter.\n")
    ThreadingHTTPServer(("0.0.0.0", PORT), Relais).serve_forever()
