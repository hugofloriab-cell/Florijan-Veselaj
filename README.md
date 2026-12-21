# Les Mains du Chef

Dépôt privé de reprise du projet de suivi des températures. Point du 21 décembre 2026.

## Retrouver les travaux

- [Application iOS HACCP Pocket](HACCP-Pocket/HACCPPocket) — base retenue pour l’application. Florijan l’a utilisée. Les corrections restent à tester.
- [Documentation de reprise](HACCP-Pocket/Docs) et [passerelle expérimentale](HACCP-Pocket/Firmware) de la branche iOS.
- [Sondes connectées](Sondes-connectees/sondes) — essais ESP32, Bluetooth et HTTP.
- [Archives](Archives) — anciens essais LMC, dont un générateur V4.3 qui dépend de la V4.2 locale. Ne pas les déployer sur la passerelle actuelle.
- [Suivi de validation](VALIDATION.md).

## Origine et limites

Copies des fichiers modifiés dans [la PR 9](https://github.com/hugofloriab-cell/Florijan-Veselaj/pull/9) au commit d39e6181637e2506f8656fdc17388a233152a6b9 et [la PR 3](https://github.com/hugofloriab-cell/Florijan-Veselaj/pull/3) au commit 05a7dfb114c6909e46f1c574fde527b93c4e61f2. Les branches d’origine gardent leur historique. Les configurations matérielles sont fournies en exemples, à copier localement sous config.h et à compléter. Le cache Python est exclu.

Le serveur Node.js et les programmes ESP32 de ces branches sont distincts du système LMC sur Mac. Les sources locales de la passerelle V4.6, du serveur Python V4.10 et des sondes Nordic restent à importer. Conserver les originaux et la base SQLite sur le Mac. Aucun relevé de production ne doit être ajouté ici.

Le projet Xcode (.xcodeproj) est à récupérer sur le Mac. Les sources Swift seules ne suffisent pas à rétablir les réglages de compilation. Pour coordonner les corrections, utiliser des branches distinctes et comparer les changements avant fusion.
