/*
 *  serveur.js — le relais de HACCP Pocket.
 *
 *  ───────────────────────────────────────────────────────────────────────
 *  CE QU'IL FAIT, ET CE QU'IL NE FERA JAMAIS
 *  ───────────────────────────────────────────────────────────────────────
 *
 *  Il reçoit les relevés que les passerelles lui poussent, et il les rend à
 *  l'application. C'est tout, pour l'instant — l'assistant viendra s'y
 *  greffer plus tard, puisqu'il a besoin de la même machine pour garder sa
 *  clé hors du binaire.
 *
 *  Ce qu'il ne fera pas : décider. Aucune règle sanitaire ici, aucun calcul
 *  de conformité, aucune alerte. Ces jugements vivent dans l'application,
 *  où ils sont lisibles et vérifiables par l'utilisateur. Un serveur qui se
 *  met à juger devient une boîte noire qu'un inspecteur ne peut pas ouvrir.
 *
 *  ───────────────────────────────────────────────────────────────────────
 *  LA CHAÎNE DE GARDE
 *  ───────────────────────────────────────────────────────────────────────
 *
 *  Une sonde garde ses relevés jusqu'à ce qu'on les acquitte. La passerelle
 *  ne les acquitte qu'après un 2xx d'ici. Et ce 2xx n'est rendu qu'une fois
 *  la transaction SQLite validée.
 *
 *  La conséquence tient en une phrase : à n'importe quel moment, couper le
 *  courant ne perd rien. Au pire un relevé arrive deux fois, et le doublon
 *  est écarté par la clé unique.
 *
 *  ───────────────────────────────────────────────────────────────────────
 *  POURQUOI SQLITE ET PAS UNE VRAIE BASE
 *  ───────────────────────────────────────────────────────────────────────
 *
 *  Un restaurant produit quelques milliers de lignes par jour. SQLite en
 *  encaisse des millions sans transpirer, et la sauvegarde est la copie
 *  d'un fichier — ce qui compte quand la personne d'astreinte est un
 *  cuisinier. Le jour où ça ne suffira plus, ce sera un bon problème.
 */

import http from "node:http";
import https from "node:https";
import { readFileSync } from "node:fs";
import { randomUUID } from "node:crypto";
/*  SQLite est maintenant dans Node.
 *
 *  `better-sqlite3` demandait une compilation native : node-gyp, un
 *  compilateur C++, et une bibliothèque qui casse à chaque nouvelle
 *  version de Node — ce qui vient d'arriver. `node:sqlite` est intégré
 *  depuis Node 22 : rien à installer, rien à compiler, et plus rien à
 *  casser le jour d'une mise à jour sur le serveur du client.
 */
import { DatabaseSync } from "node:sqlite";

const PORT = Number(process.env.PORT ?? 8080);
const FICHIER = process.env.BASE ?? "./haccp.sqlite";

/*  Le certificat, s'il y en a un.
 *
 *  CERT et CLE pointent sur les deux fichiers que donne n'importe quelle
 *  autorité — Let's Encrypt les nomme fullchain.pem et privkey.pem. Les
 *  fournir suffit : le serveur bascule en HTTPS tout seul.
 */
const CERT = process.env.CERT ?? null;
const CLE  = process.env.CLE  ?? null;

/*  Les jetons, un par site, au format « site:jeton ».
 *
 *  En variable d'environnement et jamais dans le code : ce fichier ira
 *  dans un dépôt, pas les jetons.
 */
const JETONS = new Map(
  (process.env.JETONS ?? "")
    .split(",")
    .map((p) => p.trim())
    .filter(Boolean)
    .map((p) => {
      const [site, jeton] = p.split(":");
      return [jeton, site];
    })
);

/*  En clair, seulement si on le dit tout haut.
 *
 *  Même discipline que pour les jetons, et pour la même raison : ce qui
 *  part sans chiffrement, ce sont les relevés d'un registre sanitaire ET
 *  le jeton qui y donne accès, lisibles par qui partage le réseau. Sur
 *  l'établi c'est sans conséquence ; chez un client c'en est une.
 *
 *  Rendre l'aveu obligatoire plutôt que facultatif : un oubli ne doit pas
 *  pouvoir se déployer en silence.
 */
if (!CERT && process.env.HTTP_EN_CLAIR !== "je-sais") {
  console.error("Ce serveur refuse de démarrer sans chiffrement.");
  console.error("");
  console.error("  En production :  CERT=fullchain.pem CLE=privkey.pem node serveur.js");
  console.error("  Sur l'établi  :  HTTP_EN_CLAIR=je-sais node serveur.js");
  console.error("");
  console.error("Sans certificat, les relevés ET le jeton d'accès circulent");
  console.error("en clair pour qui partage le réseau.");
  process.exit(1);
}

if (JETONS.size === 0) {
  console.error("Aucun jeton. Exemple : JETONS=comptoir-du-midi:un-secret-long");
  process.exit(1);
}

// ═══════════════════════════════════════════════════════════════════════
//  La base
// ═══════════════════════════════════════════════════════════════════════

const base = new DatabaseSync(FICHIER);

/*  WAL : un lecteur ne bloque plus un écrivain. Sans ça, l'application qui
 *  consulte pendant qu'une passerelle pousse se prend un « database is
 *  locked », et c'est exactement au coup de feu que les deux se croisent.
 */
base.exec("PRAGMA journal_mode = WAL");
base.exec("PRAGMA synchronous = NORMAL");

base.exec(`
  CREATE TABLE IF NOT EXISTS releve (
    id          TEXT PRIMARY KEY,
    site        TEXT NOT NULL,
    sonde       TEXT NOT NULL,
    mesure_a    TEXT NOT NULL,   -- ISO 8601, UTC
    centi       INTEGER,         -- température ×100, NULL si capteur muet
    humidite    INTEGER,         -- humidité ×100, NULL si pas d'hygromètre
    pile        INTEGER,
    drapeaux    INTEGER NOT NULL DEFAULT 0,
    recu_a      TEXT NOT NULL,
    passerelle  TEXT
  );

  -- L'anti-doublon. Une passerelle qui n'a pas reçu notre réponse
  -- renvoie son lot : c'est voulu, et c'est ici que ça se règle.
  CREATE UNIQUE INDEX IF NOT EXISTS releve_unique
    ON releve (site, sonde, mesure_a);

  CREATE INDEX IF NOT EXISTS releve_lecture
    ON releve (site, mesure_a DESC);

  CREATE TABLE IF NOT EXISTS sonde (
    site        TEXT NOT NULL,
    sonde       TEXT NOT NULL,
    vue_a       TEXT NOT NULL,
    centi       INTEGER,
    humidite    INTEGER,
    pile        INTEGER,
    drapeaux    INTEGER NOT NULL DEFAULT 0,
    passerelle  TEXT,
    PRIMARY KEY (site, sonde)
  );
`);

const inserer = base.prepare(`
  INSERT OR IGNORE INTO releve
    (id, site, sonde, mesure_a, centi, humidite, pile, drapeaux, recu_a, passerelle)
  VALUES
    (@id, @site, @sonde, @mesure_a, @centi, @humidite, @pile, @drapeaux, @recu_a, @passerelle)
`);

const majSonde = base.prepare(`
  INSERT INTO sonde (site, sonde, vue_a, centi, humidite, pile, drapeaux, passerelle)
  VALUES (@site, @sonde, @vue_a, @centi, @humidite, @pile, @drapeaux, @passerelle)
  ON CONFLICT(site, sonde) DO UPDATE SET
    vue_a      = excluded.vue_a,
    centi      = COALESCE(excluded.centi, sonde.centi),
    humidite   = COALESCE(excluded.humidite, sonde.humidite),
    pile       = excluded.pile,
    drapeaux   = excluded.drapeaux,
    passerelle = excluded.passerelle
  WHERE excluded.vue_a > sonde.vue_a
`);

/*  Tout le lot dans une seule transaction.
 *
 *  Ce n'est pas qu'une question de vitesse : la passerelle acquitte sa
 *  sonde sur notre réponse. Si la moitié d'un lot passait et que l'autre
 *  échouait, elle acquitterait quand même, et les relevés perdus le
 *  seraient définitivement — la sonde les aurait effacés.
 */
/*  node:sqlite n'offre pas de `db.transaction()` : on l'écrit à la main.
 *  Le `ROLLBACK` en cas d'erreur est l'essentiel — sans lui, un lot à
 *  moitié écrit serait quand même acquitté par la passerelle. */
function dansUneTransaction(travail) {
  return (...arguments_) => {
    base.exec("BEGIN IMMEDIATE");
    try {
      const resultat = travail(...arguments_);
      base.exec("COMMIT");
      return resultat;
    } catch (erreur) {
      base.exec("ROLLBACK");
      throw erreur;
    }
  };
}

/*  Rend { ecrits, refuses }, et pas seulement `ecrits`.
 *
 *  La nuance est tout l'objet du correctif : `ecrits` à zéro est un
 *  SUCCÈS NORMAL quand la passerelle renvoie un lot déjà reçu — sa
 *  réponse précédente s'était perdue, l'index unique rejette les
 *  doublons, rien n'est écrit, et il faut quand même acquitter.
 *
 *  Un relevé REFUSÉ, lui, n'entrera jamais, quel que soit le nombre de
 *  tentatives. Si la passerelle acquitte malgré lui, la sonde le libère
 *  et il est perdu pour de bon. C'est pour lui seul qu'on compte à part.
 */
const enregistrerLot = dansUneTransaction((site, passerelle, lots) => {
  const recu = new Date().toISOString();
  let ecrits = 0;
  let refuses = 0;

  for (const lot of lots) {
    const sonde = String(lot.sonde ?? "").slice(0, 32);
    if (!sonde) {
      // Sans identifiant, on ne sait pas à qui ces relevés appartiennent :
      // on les refuse tous, et on le dit, pour que la sonde les garde.
      const perdus = Math.max(1, (lot.releves ?? []).length);
      refuses += perdus;
      console.warn(`refus : ${perdus} relevé(s) sans identifiant de sonde`);
      continue;
    }

    // Le dernier relevé RETENU, pas le dernier reçu.
    //
    // Nuance apprise en testant : avec `releves.at(-1)`, un relevé dont la
    // date était refusée — horloge de passerelle déréglée — n'entrait pas
    // dans l'historique mais devenait quand même l'état courant de la
    // sonde, daté de son heure d'arrivée. Ce qu'on refuse d'écrire ne doit
    // rien devenir.
    let retenu = null;
    let dateRetenue = null;

    for (const r of lot.releves ?? []) {
      const mesure = normaliserDate(r.mesure_a);
      if (!mesure) {
        refuses += 1;
        console.warn(
          `refus : ${sonde}, date inutilisable ${JSON.stringify(r.mesure_a)}` +
          ` — horloge de la passerelle ou de la sonde à remettre à l'heure`,
        );
        continue;
      }

      if (!dateRetenue || mesure > dateRetenue) {
        retenu = r;
        dateRetenue = mesure;
      }

      const resultat = inserer.run({
        id: randomUUID(),
        site,
        sonde,
        mesure_a: mesure,
        centi: entierOuNull(r.centi),
        humidite: entierOuNull(r.humidite),
        pile: entierOuNull(r.pile),
        drapeaux: Number(r.drapeaux ?? 0) & 0xff,
        recu_a: recu,
        passerelle,
      });
      ecrits += Number(resultat.changes);
    }

    if (retenu) {
      majSonde.run({
        site,
        sonde,
        vue_a: dateRetenue,
        centi: entierOuNull(retenu.centi),
        humidite: entierOuNull(retenu.humidite),
        pile: entierOuNull(retenu.pile),
        drapeaux: Number(retenu.drapeaux ?? 0) & 0xff,
        passerelle,
      });
    }
  }

  return { ecrits, refuses };
});

// ═══════════════════════════════════════════════════════════════════════
//  Outils
// ═══════════════════════════════════════════════════════════════════════

function entierOuNull(v) {
  if (v === null || v === undefined || v === "") return null;
  const n = Number(v);
  return Number.isFinite(n) ? Math.trunc(n) : null;
}

/*  Une date venue du réseau n'est pas une date tant qu'on ne l'a pas
 *  vérifiée. On refuse aussi le futur lointain : une passerelle dont
 *  l'horloge part en vrille écrirait des relevés datés de 2038, qui
 *  resteraient en tête de liste pour toujours.
 */
function normaliserDate(valeur) {
  const d = new Date(valeur);
  if (Number.isNaN(d.getTime())) return null;

  const maintenant = Date.now();
  if (d.getTime() > maintenant + 3600_000) return null;          // +1 h
  if (d.getTime() < maintenant - 400 * 86_400_000) return null;  // −400 j
  return d.toISOString();
}

function lireCorps(requete, limite = 1_000_000) {
  return new Promise((resoudre, rejeter) => {
    let total = 0;
    const morceaux = [];
    requete.on("data", (c) => {
      total += c.length;
      if (total > limite) {
        rejeter(new Error("corps trop volumineux"));
        requete.destroy();
        return;
      }
      morceaux.push(c);
    });
    requete.on("end", () => resoudre(Buffer.concat(morceaux).toString("utf8")));
    requete.on("error", rejeter);
  });
}

function repondre(reponse, code, charge) {
  const corps = JSON.stringify(charge);
  reponse.writeHead(code, {
    "Content-Type": "application/json; charset=utf-8",
    "Cache-Control": "no-store",
    "X-Content-Type-Options": "nosniff",
  });
  reponse.end(corps);
}

/*  Le site qui va avec le jeton présenté, ou `null`.
 *
 *  Comparaison en temps constant volontairement omise : les jetons font
 *  trente-deux caractères aléatoires, et une attaque temporelle sur une
 *  table en mémoire derrière un réseau n'est pas le risque de ce service.
 *  Ce qui compte, c'est qu'ils soient longs et jamais écrits dans le code.
 */
function siteDe(requete) {
  const entete = requete.headers.authorization ?? "";
  const jeton = entete.startsWith("Bearer ") ? entete.slice(7).trim() : "";
  return JETONS.get(jeton) ?? null;
}

// ═══════════════════════════════════════════════════════════════════════
//  Les routes
// ═══════════════════════════════════════════════════════════════════════

const traiter = async (requete, reponse) => {
  const url = new URL(requete.url, "http://local");

  if (url.pathname === "/v1/sante") {
    return repondre(reponse, 200, { etat: "ok", heure: new Date().toISOString() });
  }

  const site = siteDe(requete);
  if (!site) return repondre(reponse, 401, { erreur: "jeton invalide" });

  // ── La passerelle pousse ses relevés
  if (requete.method === "POST" && url.pathname === "/v1/releves") {
    let charge;
    try {
      charge = JSON.parse(await lireCorps(requete));
    } catch {
      return repondre(reponse, 400, { erreur: "JSON illisible" });
    }

    const passerelle = String(charge.passerelle ?? "").slice(0, 32) || null;
    const lots = Array.isArray(charge.sondes) ? charge.sondes : [];
    if (lots.length === 0) return repondre(reponse, 400, { erreur: "aucune sonde" });

    try {
      const { ecrits, refuses } = enregistrerLot(site, passerelle, lots);
      // Le 200 n'est rendu qu'ici : la transaction est validée.
      //
      // Mais un 200 ne vaut plus permission d'acquitter tout le lot : la
      // passerelle doit lire `refuses`. Tant qu'il n'est pas à zéro, un
      // relevé de ce lot n'est entré nulle part et la sonde doit le garder.
      return repondre(reponse, 200, { ecrits, refuses });
    } catch (erreur) {
      console.error("écriture refusée :", erreur.message);
      return repondre(reponse, 500, { erreur: "écriture refusée" });
    }
  }

  // ── L'application lit
  if (requete.method === "GET" && url.pathname === "/v1/releves") {
    const depuis = normaliserDate(url.searchParams.get("depuis"))
      ?? new Date(Date.now() - 7 * 86_400_000).toISOString();
    const sonde = url.searchParams.get("sonde");
    const limite = Math.min(Number(url.searchParams.get("limite") ?? 5000), 20_000);

    const lignes = sonde
      ? base.prepare(`SELECT sonde, mesure_a, centi, humidite, pile, drapeaux
                        FROM releve WHERE site = ? AND sonde = ? AND mesure_a > ?
                       ORDER BY mesure_a LIMIT ?`).all(site, sonde, depuis, limite)
      : base.prepare(`SELECT sonde, mesure_a, centi, humidite, pile, drapeaux
                        FROM releve WHERE site = ? AND mesure_a > ?
                       ORDER BY mesure_a LIMIT ?`).all(site, depuis, limite);

    return repondre(reponse, 200, { releves: lignes });
  }

  // ── Les sondes qui se taisent
  if (requete.method === "GET" && url.pathname === "/v1/alertes") {
    return repondre(reponse, 200, { silencieuses: sondesMuettes(site) });
  }

  // ── L'état courant de chaque sonde
  if (requete.method === "GET" && url.pathname === "/v1/sondes") {
    const lignes = base
      .prepare(`SELECT sonde, vue_a, centi, humidite, pile, drapeaux, passerelle
                  FROM sonde WHERE site = ? ORDER BY sonde`)
      .all(site);
    return repondre(reponse, 200, { sondes: lignes });
  }

  repondre(reponse, 404, { erreur: "route inconnue" });
};

/* ============ Le silence d'une sonde ============
 *
 *  Le 23 décembre, une sonde est restée figée une heure et demie, puis sept
 *  minutes de plus l'après-midi : alimentée, LED allumée, et muette. Rien
 *  dans le système ne s'en est plaint. Chez un client, ça donne un trou
 *  silencieux dans le registre — pas une alerte, pas un voyant rouge : un
 *  blanc, que le restaurateur découvre le jour du contrôle.
 *
 *  Un chien de garde dans la sonde ne suffit pas : ce jour-là le blocage
 *  s'est produit avant même que son programme démarre, hors de portée de
 *  tout logiciel embarqué. Le serveur, lui, voit tout : il sait quand une
 *  sonde a parlé pour la dernière fois, quelle qu'en soit la cause.
 *
 *  C'est donc ici, et seulement ici, que la protection est complète.
 *
 *  Ce code DÉTECTE. Il ne prévient personne : porter l'alerte jusqu'au chef
 *  est le travail de l'application, qui lit /v1/alertes. La séparation est
 *  volontaire — un registre réglementaire ne doit pas dépendre d'un envoi
 *  de notification pour savoir qu'il a un trou.
 */

/* Cadence attendue, en minutes. 30 = celle de la fiche. Au banc, la sonde
   mesure toutes les minutes : lancer avec CADENCE_MIN=1. */
const CADENCE_MIN = Number(process.env.CADENCE_MIN ?? 30);

/*  Deux fois la cadence, et pas une : un seul relevé manqué peut n'être
 *  qu'un tour de passerelle perdu, ce qui est normal et se rattrape. Deux
 *  d'affilée, non. */
const SILENCE_FACTEUR = Number(process.env.SILENCE_FACTEUR ?? 2);

const SILENCE_MS = CADENCE_MIN * SILENCE_FACTEUR * 60_000;

function sondesMuettes(site) {
  const lignes = base
    .prepare(`SELECT sonde, vue_a, pile, passerelle FROM sonde WHERE site = ?`)
    .all(site);

  const maintenant = Date.now();
  const muettes = [];

  for (const l of lignes) {
    const silence = maintenant - Date.parse(l.vue_a);
    if (silence < SILENCE_MS) continue;

    muettes.push({
      sonde:       l.sonde,
      vue_a:       l.vue_a,
      silence_min: Math.floor(silence / 60_000),
      seuil_min:   CADENCE_MIN * SILENCE_FACTEUR,
      pile:        l.pile,
      passerelle:  l.passerelle,
    });
  }

  return muettes;
}

/*  La surveillance tourne même si personne n'interroge /v1/alertes : sans
 *  cela, une sonde muette le resterait jusqu'à ce qu'on pense à regarder,
 *  ce qui est exactement le défaut qu'on corrige.
 *
 *  On ne prévient qu'une fois par épisode, et on annonce aussi le retour :
 *  un journal qui répète la même alarme toutes les minutes finit par ne
 *  plus être lu.
 */
const dejaSignalees = new Set();

function surveiller() {
  for (const site of JETONS.values()) {
    const muettes = sondesMuettes(site);
    const nomsMuets = new Set(muettes.map((m) => m.sonde));

    for (const m of muettes) {
      const cle = `${site}/${m.sonde}`;
      if (dejaSignalees.has(cle)) continue;
      dejaSignalees.add(cle);

      const t = new Date().toLocaleTimeString("fr-FR");
      console.log(`\n[${t}] ⚠  SILENCE — ${site} / ${m.sonde}`);
      console.log(`  rien depuis ${m.silence_min} min (seuil ${m.seuil_min} min)`);
      console.log(`  dernière fois vue : ${m.vue_a}`);
      console.log(`  le registre a un trou tant que ça dure\n`);
    }

    for (const cle of dejaSignalees) {
      if (!cle.startsWith(`${site}/`)) continue;
      const nom = cle.slice(site.length + 1);
      if (nomsMuets.has(nom)) continue;

      dejaSignalees.delete(cle);
      const t = new Date().toLocaleTimeString("fr-FR");
      console.log(`[${t}] ✓  ${site} / ${nom} a repris la parole`);
    }
  }
}

const veille = setInterval(surveiller, 60_000);
veille.unref();   /* ne retient pas le processus à l'arrêt */

/*  HTTPS dès qu'un certificat est là, HTTP sinon — et il a fallu l'avouer
 *  plus haut pour en arriver ici. */
const serveur = CERT
  ? https.createServer(
      { cert: readFileSync(CERT), key: readFileSync(CLE ?? CERT) },
      traiter,
    )
  : http.createServer(traiter);

serveur.listen(PORT, () => {
  console.log(CERT ? `chiffré (certificat ${CERT})`
                   : "EN CLAIR — établi seulement, jamais chez un client");
  console.log(`relais HACCP Pocket — port ${PORT}, base ${FICHIER}`);
  console.log(`${JETONS.size} site(s) : ${[...JETONS.values()].join(", ")}`);
  console.log(`alerte de silence : au-delà de ${CADENCE_MIN * SILENCE_FACTEUR} min sans relevé`);
});

/*  Fermeture propre : SQLite en WAL doit poser son point de contrôle,
 *  sinon un redémarrage laisse un fichier -wal qui grossit sans fin.
 */
for (const signal of ["SIGTERM", "SIGINT"]) {
  process.on(signal, () => {
    serveur.close(() => {
      base.exec("PRAGMA wal_checkpoint(TRUNCATE)");
      base.close();
      process.exit(0);
    });
  });
}
