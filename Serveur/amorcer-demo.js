/*  Remplit la base avec un restaurant de démonstration.
 *
 *  Pourquoi : développer l'app devant des écrans vides ne dit rien. Un
 *  graphique sans points ne montre ni ses marges, ni ses étiquettes, ni
 *  ce qu'il devient quand une alerte dure trois heures. Ces données-là
 *  existent pour que l'app soit jugeable.
 *
 *  Elles sont INVENTÉES, et le disent : chaque relevé porte le drapeau
 *  SIMULATION (0x40). L'app peut ainsi afficher un bandeau « données de
 *  démonstration » — et surtout, rien ici ne doit jamais ressembler à un
 *  registre sanitaire réel. Un registre HACCP est un document légal.
 *
 *    node amorcer-demo.js            → remplit ./haccp.sqlite
 *    BASE=./autre.sqlite node amorcer-demo.js
 */

import { DatabaseSync } from "node:sqlite";

const FICHIER = process.env.BASE ?? "./haccp.sqlite";
const SITE    = process.env.SITE ?? "essai";
const JOURS   = Number(process.env.JOURS ?? 3);
const PAS_MIN = 15;

const DRAPEAU_HORLOGE    = 0x01;
const DRAPEAU_ALERTE     = 0x02;
const DRAPEAU_PILE       = 0x04;
const DRAPEAU_SIMULATION = 0x40;

/*  Cinq équipements, comme les cinq sondes achetées. La consigne et la
 *  dérive imitent un vrai comportement : un frigo ouvert souvent remonte,
 *  un congélateur bouge peu. */
const EQUIPEMENTS = [
  { sonde: "HACCP-A101", nom: "Frigo légumes",   cible:  4.0, amplitude: 1.8, pile:  92 },
  { sonde: "HACCP-B202", nom: "Frigo viandes",   cible:  2.0, amplitude: 1.0, pile:  88 },
  { sonde: "HACCP-C303", nom: "Congélateur",     cible: -19.0, amplitude: 0.6, pile:  97 },
  { sonde: "HACCP-D404", nom: "Chambre froide",  cible:  5.0, amplitude: 1.2, pile:  15 },
  { sonde: "HACCP-E505", nom: "Vitrine dessert", cible:  6.0, amplitude: 2.2, pile:  74 },
];

/*  Deux incidents, parce qu'une app qui n'a jamais vu d'alerte ne sait
 *  pas les afficher. Le premier est court — une porte restée ouverte en
 *  plein service. Le second dure, et c'est celui qui compte : c'est la
 *  panne qu'un inspecteur viendrait chercher. */
const INCIDENTS = [
  { sonde: "HACCP-A101", debutH: 30, dureeH: 2,  derive:  5.5 },
  { sonde: "HACCP-E505", debutH: 11, dureeH: 7,  derive:  4.0 },
];

const base = new DatabaseSync(FICHIER);

base.exec(`
  CREATE TABLE IF NOT EXISTS releve (
    id TEXT PRIMARY KEY, site TEXT NOT NULL, sonde TEXT NOT NULL,
    mesure_a TEXT NOT NULL, centi INTEGER, humidite INTEGER,
    pile INTEGER, drapeaux INTEGER NOT NULL DEFAULT 0,
    recu_a TEXT NOT NULL, passerelle TEXT);
  CREATE UNIQUE INDEX IF NOT EXISTS releve_unique ON releve (site, sonde, mesure_a);
  CREATE INDEX IF NOT EXISTS releve_lecture ON releve (site, mesure_a DESC);
  CREATE TABLE IF NOT EXISTS sonde (
    site TEXT NOT NULL, sonde TEXT NOT NULL, vue_a TEXT NOT NULL,
    centi INTEGER, humidite INTEGER, pile INTEGER,
    drapeaux INTEGER NOT NULL DEFAULT 0, passerelle TEXT,
    PRIMARY KEY (site, sonde));
`);

/*  On efface d'abord LA DÉMONSTRATION SEULE : les relevés marqués
 *  simulation. Un vrai relevé déjà dans la base survit — relancer ce
 *  script ne doit jamais détruire des mesures réelles. */
const efface = base.prepare(
  "DELETE FROM releve WHERE site = ? AND (drapeaux & ?) != 0");
const partis = efface.run(SITE, DRAPEAU_SIMULATION).changes;
if (partis) console.log(`${partis} relevé(s) de démonstration remplacés`);

const poser = base.prepare(`
  INSERT INTO releve (id, site, sonde, mesure_a, centi, humidite,
                      pile, drapeaux, recu_a, passerelle)
  VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  ON CONFLICT(site, sonde, mesure_a) DO NOTHING`);

const marquer = base.prepare(`
  INSERT INTO sonde (site, sonde, vue_a, centi, humidite, pile, drapeaux, passerelle)
  VALUES (?, ?, ?, ?, ?, ?, ?, ?)
  ON CONFLICT(site, sonde) DO UPDATE SET
    vue_a = excluded.vue_a, centi = excluded.centi,
    pile = excluded.pile, drapeaux = excluded.drapeaux,
    passerelle = excluded.passerelle`);

const PASSERELLE = "PASS-DEMO";
const maintenant = Date.now();
const debut = maintenant - JOURS * 24 * 3600 * 1000;
let total = 0, alertes = 0;

base.exec("BEGIN IMMEDIATE");
try {
  for (const e of EQUIPEMENTS) {
    let dernier = null;

    for (let t = debut; t <= maintenant; t += PAS_MIN * 60 * 1000) {
      const date = new Date(t);
      const heures = (t - debut) / 3600000;

      /*  Une oscillation lente (le cycle du compresseur) plus un peu de
       *  bruit. Rien d'aléatoire pur : deux lancements donnent la même
       *  courbe, ce qui rend une capture d'écran reproductible. */
      const phase = Math.sin(heures * 1.7 + e.cible) * e.amplitude;
      const grain = Math.sin(heures * 11.3) * 0.15;
      let valeur = e.cible + phase * 0.5 + grain;

      let drapeaux = DRAPEAU_HORLOGE | DRAPEAU_SIMULATION;

      for (const i of INCIDENTS) {
        if (i.sonde !== e.sonde) continue;
        if (heures < i.debutH || heures > i.debutH + i.dureeH) continue;
        /*  Montée puis redescente : une alerte réelle n'est pas un créneau. */
        const avance = (heures - i.debutH) / i.dureeH;
        valeur += i.derive * Math.sin(avance * Math.PI);
      }

      const limite = e.cible < -5 ? -15 : 8;
      if (valeur > limite) { drapeaux |= DRAPEAU_ALERTE; alertes++; }
      if (e.pile < 20) drapeaux |= DRAPEAU_PILE;

      const centi = Math.round(valeur * 100);
      const iso = date.toISOString().replace(/\.\d+Z$/, "Z");

      poser.run(`${e.sonde}-${t}`, SITE, e.sonde, iso, centi, null,
                e.pile, drapeaux, iso, PASSERELLE);
      total++;
      dernier = { iso, centi, drapeaux };
    }

    marquer.run(SITE, e.sonde, dernier.iso, dernier.centi, null,
                e.pile, dernier.drapeaux, PASSERELLE);
  }
  base.exec("COMMIT");
} catch (erreur) {
  base.exec("ROLLBACK");
  throw erreur;
}

console.log(`\nbase   : ${FICHIER}`);
console.log(`site   : ${SITE}`);
console.log(`sondes : ${EQUIPEMENTS.length}`);
console.log(`relevés: ${total} sur ${JOURS} jour(s), un toutes les ${PAS_MIN} min`);
console.log(`alertes: ${alertes} relevé(s) hors limite`);
console.log(`pile faible : HACCP-D404 (15 %)`);
console.log(`\nTous portent le drapeau 0x40 — données inventées, pas un registre.`);
base.close();
