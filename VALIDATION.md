# Vérifications de reprise

## Observations sur le prototype en simulation

- [x] V4.5 — journal retrouvé après redémarrage, 1 945 relevés au démarrage observé.
- [x] V4.6 — copie des sources vérifiée par diff et compilation réussie avec la bibliothèque NimBLE locale et le profil huge_app.
- [ ] V4.6 — confirmer le téléversement par le journal de démarrage et le retour des deux sondes.
- [ ] Couper puis rétablir le Wi-Fi. Vérifier la reprise sans redémarrage, le rattrapage complet et l’absence de numéros en double.
- [ ] Examiner les 94 mesures sans heure. Conserver toute heure inconnue en l’absence de référence fiable dans la même session.

## Avant intégration iOS

- [ ] Documenter une correspondance entre les annonces BLE Nordic et les données attendues par l’application.
- [ ] Simuler une écriture SwiftData refusée et vérifier que la sonde conserve ses relevés.
- [ ] Tester un paquet manquant et un lot contenant une date invalide. Ne confirmer que les mesures persistées et contiguës.
- [ ] Restaurer une sauvegarde sur une base de test et comparer les associations, les mesures brutes et les dates.
- [ ] Vérifier séparément la communication avec la passerelle et la fraîcheur des données de chaque sonde.
