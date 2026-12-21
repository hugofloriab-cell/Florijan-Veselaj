//
//  AppRootView.swift
//  HACCPPocket
//
//  Racine réelle de l'application : elle ouvre le registre de l'établissement
//  actif et le rouvre à chaque bascule.
//
//  Le conteneur SwiftData vit ici plutôt que dans la scène, parce qu'il doit
//  pouvoir être remplacé : changer d'établissement, c'est ouvrir un autre
//  fichier de base. Le `.id` force la reconstruction complète de l'interface,
//  faute de quoi les `@Query` continueraient d'interroger l'ancien registre.
//

import SwiftUI
import SwiftData

struct AppRootView: View {

    @Environment(EstablishmentDirectory.self) private var directory

    @State private var store: AppSchema.StoreResult?
    @State private var loadedSiteID: UUID?

    var body: some View {
        Group {
            if let store, loadedSiteID == directory.activeSiteID {
                RootView()
                    .modelContainer(store.container)
                    .environment(\.storeOutcome, store.outcome)
                    .environment(ProbeBluetooth.shared)
                    .id(directory.activeSiteID)
                    .task(id: directory.activeSiteID) {
                        collectProbes(into: store.container)
                    }
            } else {
                loadingView
            }
        }
        .task(id: directory.activeSiteID) {
            openActiveSite()
        }
    }

    /// Branche le ramassage des sondes sur le registre qui vient de s'ouvrir.
    ///
    /// Ici et non dans l'écran Températures : l'écoute doit tourner quel que
    /// soit l'onglet affiché, et même l'application en arrière-plan. Mais
    /// elle doit écrire dans le bon registre — changer d'établissement
    /// change de base — d'où ce rebranchement à chaque ouverture.
    private func collectProbes(into container: ModelContainer) {
        let recorder = ProbeRecorder(context: container.mainContext)

        ProbeBluetooth.shared.onStatus = { recorder.updateStatus($0) }
        ProbeBluetooth.shared.onHistory = { recorder.recordHistory($0, $1) }
        ProbeBluetooth.shared.startCollecting()

        recorder.writeDailySummaries()
        recorder.purgeOldSamples()
    }

    private var loadingView: some View {
        VStack(spacing: 14) {
            BrandLogo(size: 64)
            ProgressView()
            Text("Ouverture du registre…")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
    }

    @MainActor
    private func openActiveSite() {
        let site = directory.activeSite
        store = AppSchema.openStore(for: site)
        loadedSiteID = site.id
    }
}
