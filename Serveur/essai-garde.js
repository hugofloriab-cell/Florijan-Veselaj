#!/usr/bin/env node
/*
 *  essai-garde.js — mettre les gardes de la passerelle à l'épreuve,
 *                   sur le vrai matériel.
 *
 *  ═══════════════════════════════════════════════════════════════════
 *  POURQUOI UN SERVEUR À PART
 *  ═══════════════════════════════════════════════════════════════════
 *
 *  Pour voir une garde se déclencher, il faut un serveur qui refuse. Or
 *  le vrai serveur n'a aucune raison de refuser, et il ne doit SURTOUT
 *  pas recevoir un réglage « refuse tout » : un service qui tient des
 *  registres réglementaires n'a pas de bouton « mens-moi ». Un tel
 *  réglage finit toujours par être activé par erreur un jour.
 *
 *  Ce fichier est donc un imposteur assumé. Il parle le même protocole,
 *  il n'écrit RIEN, et il n'a aucune base de données. On l'arrête à la
 *  fin de l'essai.
 *
 *  ═══════════════════════════════════════════════════════════════════
 *  CE QUE L'ESSAI PROUVE
 *  ═══════════════════════════════════════════════════════════════════
 *
 *  Quatre scènes, jouées dans l'ordre, une par envoi de la passerelle.
 *  Les trois premières doivent faire REFUSER l'acquittement ; la
 *  quatrième laisse enfin passer.
 *
 *  La preuve n'est pas qu'un message s'affiche. Elle est que le MÊME
 *  relevé revienne aux scènes suivantes : s'il revient, c'est que la
 *  sonde ne l'a pas effacé. S'il avait disparu, la donnée serait perdue
 *  sans que personne ne le sache — c'est très exactement le défaut B02.
 *
 *  ═══════════════════════════════════════════════════════════════════
 *  COMMENT S'EN SERVIR
 *  ═══════════════════════════════════════════════════════════════════
 *
 *      1. Arrêter le vrai serveur (Ctrl-C dans sa fenêtre).
 *      2. node essai-garde.js
 *      3. Regarder le moniteur série de la passerelle.
 *      4. Ctrl-C, puis relancer le vrai serveur : les relevés gardés
 *         partent enfin pour de bon.
 *
 *  Rien à modifier dans config.h : même port, même jeton.
 */

import http from "node:http";

const PORT  = Number(process.env.PORT ?? 8080);
const JETON = process.env.JETON ?? "jeton-prototype";

/* ═══════════════════════ Les quatre scènes ═══════════════════════ */

const scenes = [
  {
    nom: "TOUT REFUSÉ",
    explique: "le serveur accepte le lot mais dit qu'il n'a rien écrit",
    attendu: 'NON ACQUITTÉ : N relevé(s) refusés par le serveur',
    jouer: (combien) => ({
      code: 200,
      corps: JSON.stringify({ ecrits: 0, refuses: combien }),
    }),
  },
  {
    nom: "RÉPONSE TRONQUÉE",
    explique: "la réponse est coupée en plein milieu, comme un réseau qui lâche",
    attendu: 'réponse incomplète (N octets) : rien ne sera acquitté',
    jouer: (combien) => {
      const entier = JSON.stringify({ ecrits: combien, refuses: 0 });
      return { code: 200, corps: entier.slice(0, Math.floor(entier.length / 2)) };
    },
  },
  {
    nom: "VIEUX SERVEUR",
    explique: "un 200 qui ne dit pas combien il a refusé — l'ancien format",
    attendu: 'NON ACQUITTÉ : le serveur ne dit pas combien il a refusé',
    jouer: (combien) => ({
      code: 200,
      corps: JSON.stringify({ ecrits: combien }),
    }),
  },
  {
    nom: "ENFIN BON",
    explique: "zéro refus, confirmé : cette fois la sonde peut oublier",
    attendu: 'serveur : N écrits, 0 refusés  puis  acquitté jusqu’à N-1',
    jouer: (combien) => ({
      code: 200,
      corps: JSON.stringify({ ecrits: combien, refuses: 0 }),
    }),
  },
];

let scene = 0;
let vus = new Map();   /* identifiant de relevé → nombre de fois vu */

/* ═══════════════════════ Affichage ═══════════════════════ */

const trait = "─".repeat(66);

function lireCorps(requete) {
  return new Promise((ok, non) => {
    let morceaux = "";
    requete.on("data", (m) => {
      morceaux += m;
      if (morceaux.length > 1_000_000) non(new Error("corps trop volumineux"));
    });
    requete.on("end", () => ok(morceaux));
    requete.on("error", non);
  });
}

const serveur = http.createServer(async (requete, reponse) => {
  const entete = requete.headers.authorization ?? "";
  const jeton = entete.startsWith("Bearer ") ? entete.slice(7).trim() : "";

  if (jeton !== JETON) {
    reponse.writeHead(401, { "Content-Type": "application/json" });
    return reponse.end(JSON.stringify({ erreur: "jeton invalide" }));
  }

  /*  La passerelle demande l'heure sur cette route quand le NTP est muet.
   *  On la lui donne : sans horloge, elle ne transmet rien et l'essai ne
   *  démarre jamais. */
  if (requete.method !== "POST") {
    reponse.writeHead(200, {
      "Content-Type": "application/json",
      "Date": new Date().toUTCString(),
    });
    return reponse.end(JSON.stringify({ sondes: [], releves: [] }));
  }

  let charge;
  try { charge = JSON.parse(await lireCorps(requete)); }
  catch {
    reponse.writeHead(400, { "Content-Type": "application/json" });
    return reponse.end(JSON.stringify({ erreur: "JSON illisible" }));
  }

  const lots = Array.isArray(charge.sondes) ? charge.sondes : [];
  let combien = 0;
  const identifiants = [];
  for (const lot of lots) {
    const releves = Array.isArray(lot.releves) ? lot.releves : [];
    combien += releves.length;
    for (const r of releves) identifiants.push(`${lot.sonde}@${r.mesure_a}`);
  }

  const s = scenes[Math.min(scene, scenes.length - 1)];
  const { code, corps } = s.jouer(combien);

  console.log(`\n${trait}`);
  console.log(`  SCÈNE ${scene + 1}/${scenes.length} — ${s.nom}`);
  console.log(`  ${s.explique}`);
  console.log(trait);
  console.log(`  passerelle ${charge.passerelle ?? "?"} — ${combien} relevé(s)`);

  /*  Le cœur de l'essai : un relevé déjà vu est un relevé que la sonde
   *  n'a PAS effacé. C'est ça, et rien d'autre, qui prouve la garde. */
  let revenus = 0;
  for (const id of identifiants) {
    const fois = (vus.get(id) ?? 0) + 1;
    vus.set(id, fois);
    if (fois > 1) revenus++;
  }
  if (revenus > 0) {
    console.log(`  ✅ ${revenus} relevé(s) DÉJÀ VUS : la sonde les avait gardés.`);
  } else if (scene > 0) {
    console.log(`  ⚠️  aucun relevé déjà vu — nouveau lot, ou relevés perdus.`);
  }

  console.log(`  → je réponds ${code}, corps : ${corps}`);
  console.log(`  la passerelle doit tracer :`);
  console.log(`      ${s.attendu}`);
  if (scene < scenes.length - 1) {
    console.log(`  (scène suivante au prochain envoi)`);
  } else {
    console.log(`  Essai terminé. Ctrl-C, puis relancez le vrai serveur.`);
  }

  scene++;

  reponse.writeHead(code, { "Content-Type": "application/json" });
  reponse.end(corps);
});

serveur.listen(PORT, () => {
  console.log(trait);
  console.log("  RELAIS D'ESSAI — il n'écrit rien, il ne garde rien");
  console.log(`  port ${PORT}, jeton attendu : ${JETON}`);
  console.log(trait);
  console.log("  Quatre scènes, une par envoi de la passerelle :");
  scenes.forEach((s, i) => console.log(`    ${i + 1}. ${s.nom} — ${s.explique}`));
  console.log(trait);
  console.log("  Ce qu'il faut regarder : que les MÊMES relevés reviennent.");
  console.log("  Un relevé qui revient est un relevé qui n'a pas été perdu.");
  console.log(trait);
});
