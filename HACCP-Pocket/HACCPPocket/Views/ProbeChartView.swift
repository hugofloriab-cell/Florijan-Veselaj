//
//  ProbeChartView.swift
//  HACCPPocket
//
//  La courbe d'une sonde, et son plein écran.
//
//  ─────────────────────────────────────────────────────────────────────────
//  CE QUE LA COURBE DOIT MONTRER, ET CE QU'ELLE NE DOIT PAS LISSER
//  ─────────────────────────────────────────────────────────────────────────
//
//  Une courbe de température en cuisine n'est pas un graphique décoratif :
//  c'est la pièce qu'on montrera à un contrôleur pour expliquer un écart.
//  Trois conséquences :
//
//    · la plage de conformité est dessinée en fond, pour qu'on voie d'un
//      coup d'œil ce qui en sort — sans avoir à lire l'axe ;
//    · chaque mesure hors plage porte un point rouge. Une courbe lissée qui
//      traverse la plage sans rien marquer laisserait croire que tout va
//      bien ;
//    · le minimum et le maximum sont annotés, parce que ce sont les deux
//      seules valeurs qu'un inspecteur regarde vraiment.
//
//  L'axe vertical ne démarre pas à zéro mais s'ajuste aux données ET à la
//  plage : sur un congélateur à −20 °C, forcer le zéro écraserait la courbe
//  en bas de l'écran et rendrait tout écart invisible.
//

import Charts
import SwiftData
import SwiftUI

// MARK: - Fenêtre d'observation

enum ProbeChartWindow: String, CaseIterable, Identifiable {
    case sixHours, day, week

    var id: String { rawValue }

    var label: String {
        switch self {
        case .sixHours: "6 h"
        case .day:      "24 h"
        case .week:     "7 j"
        }
    }

    var duration: TimeInterval {
        switch self {
        case .sixHours: 6 * 3600
        case .day:      24 * 3600
        case .week:     7 * 24 * 3600
        }
    }

    var axisStride: (Calendar.Component, Int) {
        switch self {
        case .sixHours: (.hour, 1)
        case .day:      (.hour, 6)
        case .week:     (.day, 1)
        }
    }
}

// MARK: - La carte, dans la fiche de la sonde

struct ProbeChartCard: View {

    let probe: TemperatureProbe

    @State private var showsFullScreen = false

    private var samples: [ProbeSample] {
        ProbeChartData.samples(of: probe, within: .day)
    }

    var body: some View {
        VStack(spacing: 12) {
            ProbeStatusStrip(probe: probe)

            ProbeChartSummary(samples: samples, range: probe.equipment?.acceptedRange)

            ProbeChartCanvas(
                samples: samples,
                range: probe.equipment?.acceptedRange,
                window: .day,
                selection: .constant(nil),
                showsPoints: false
            )
            .frame(height: probe.hasHumiditySensor ? 140 : 180)

            if probe.hasHumiditySensor {
                ProbeHumidityCanvas(
                    samples: samples,
                    range: probe.equipment?.acceptedHumidityRange,
                    window: .day,
                    selection: .constant(nil)
                )
                .frame(height: 64)
            }

            if !samples.isEmpty {
                Label("Toucher pour agrandir", systemImage: "arrow.up.left.and.arrow.down.right")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(.rect)
        .onTapGesture { if !samples.isEmpty { showsFullScreen = true } }
        .fullScreenCover(isPresented: $showsFullScreen) {
            ProbeChartDetail(probe: probe)
        }
        .overlay {
            if samples.isEmpty {
                ContentUnavailableView(
                    "Aucune mesure",
                    systemImage: "chart.xyaxis.line",
                    description: Text("Les relevés arriveront à la prochaine fenêtre radio.")
                )
            }
        }
    }
}

/// L'état de la sonde elle-même : est-elle joignable, et tiendra-t-elle ?
///
/// Deux informations qui ne concernent pas la température mais décident de
/// sa valeur. Une courbe magnifique issue d'une sonde muette depuis trois
/// jours ne prouve rien, et une pile à 8 % annonce un trou dans le registre
/// la semaine prochaine. Elles se lisent donc avec la courbe, pas ailleurs.
struct ProbeStatusStrip: View {

    let probe: TemperatureProbe

    var body: some View {
        HStack(spacing: 14) {
            Label {
                Text(signalLabel)
            } icon: {
                Image(systemName: probe.isSilent
                      ? "dot.radiowaves.left.and.right"
                      : "dot.radiowaves.forward")
            }
            .foregroundStyle(probe.isSilent ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))

            Spacer()

            if probe.batteryPercent >= 0 {
                Label {
                    Text("\(probe.batteryPercent) %").monospacedDigit()
                } icon: {
                    Image(systemName: batterySymbol)
                }
                .foregroundStyle(probe.isBatteryLow
                                 ? AnyShapeStyle(.red)
                                 : AnyShapeStyle(.secondary))
            }
        }
        .font(.caption.weight(.medium))
        .labelStyle(.titleAndIcon)
    }

    private var signalLabel: String {
        guard let seen = probe.lastSeenAt else { return "Jamais vue" }
        if probe.isSilent { return "Muette depuis \(Self.elapsed(seen))" }
        return "Vue \(Self.elapsed(seen))"
    }

    /// Les paliers d'icône d'Apple : 0, 25, 50, 75, 100. Choisir le plus
    /// proche évite d'annoncer une pile pleine à 60 %.
    private var batterySymbol: String {
        switch probe.batteryPercent {
        case ..<13:  "battery.0percent"
        case ..<38:  "battery.25percent"
        case ..<63:  "battery.50percent"
        case ..<88:  "battery.75percent"
        default:     "battery.100percent"
        }
    }

    private static func elapsed(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "fr_FR")
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: .now)
    }
}

// MARK: - Le plein écran

struct ProbeChartDetail: View {

    @Environment(\.dismiss) private var dismiss

    let probe: TemperatureProbe

    @State private var window: ProbeChartWindow = .day
    @State private var selectedDate: Date?

    private var samples: [ProbeSample] {
        ProbeChartData.samples(of: probe, within: window)
    }

    private var selected: ProbeSample? {
        ProbeChartData.nearest(to: selectedDate, in: samples)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Période", selection: $window) {
                    ForEach(ProbeChartWindow.allCases) { choice in
                        Text(choice.label).tag(choice)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.bottom, 10)

                ProbeStatusStrip(probe: probe)
                    .padding(.horizontal)
                    .padding(.bottom, 10)

                // Le relevé pointé prend la place du résumé : sur un écran de
                // téléphone, afficher les deux obligerait à rétrécir la courbe,
                // qui est précisément ce qu'on est venu regarder.
                Group {
                    if let selected {
                        ProbeChartReadout(
                            sample: selected,
                            range: probe.equipment?.acceptedRange,
                            humidityRange: probe.equipment?.acceptedHumidityRange
                        )
                    } else {
                        ProbeChartSummary(
                            samples: samples,
                            range: probe.equipment?.acceptedRange
                        )
                    }
                }
                .padding(.horizontal)
                .animation(.easeOut(duration: 0.15), value: selected?.measuredAt)

                ProbeChartCanvas(
                    samples: samples,
                    range: probe.equipment?.acceptedRange,
                    window: window,
                    selection: $selectedDate,
                    showsPoints: samples.count <= 200
                )
                .frame(maxHeight: probe.hasHumiditySensor ? 190 : .infinity)
                .padding(.horizontal)
                .padding(.top, 8)

                // Deux courbes empilées plutôt qu'un double axe vertical.
                // Superposer des degrés et des pour-cent sur un même cadre
                // oblige à lire quelle échelle va avec quelle couleur, et on
                // finit par croire qu'une courbe en croise une autre alors
                // qu'elles n'ont aucun rapport. Empilées, l'axe des temps
                // reste commun et chaque grandeur garde le sien.
                if probe.hasHumiditySensor {
                    HStack {
                        Text("Humidité relative")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal)
                    .padding(.top, 10)

                    ProbeHumidityCanvas(
                        samples: samples,
                        range: probe.equipment?.acceptedHumidityRange,
                        window: window,
                        selection: $selectedDate
                    )
                    .frame(height: 96)
                    .padding(.horizontal)
                }

                readingsList
            }
            .navigationTitle(probe.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("OK") { dismiss() }
                }
            }
            .overlay {
                if samples.isEmpty {
                    ContentUnavailableView(
                        "Aucune mesure sur cette période",
                        systemImage: "chart.xyaxis.line",
                        description: Text("Choisissez une période plus large.")
                    )
                }
            }
        }
    }

    /// La liste, sous la courbe.
    ///
    /// Le curseur donne déjà la date et l'heure du point pointé, mais lire
    /// une valeur précise au doigt sur un téléphone relève de l'adresse. La
    /// liste, elle, se recopie sans se tromper sur un registre papier.
    private var readingsList: some View {
        List {
            Section {
                ForEach(samples.reversed()) { sample in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(sample.measuredAt.formatted(date: .omitted, time: .shortened))
                                .font(.subheadline)
                                .monospacedDigit()
                            Text(sample.measuredAt.formatted(date: .abbreviated, time: .omitted))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        if sample.quality == .suspect {
                            Image(systemName: "questionmark.circle")
                                .foregroundStyle(.orange)
                        }

                        Text(AppFormatters.temperature(sample.value))
                            .font(.headline)
                            .monospacedDigit()
                            .foregroundStyle(
                                ProbeChartData.isCompliant(sample, probe.equipment?.acceptedRange)
                                    ? AnyShapeStyle(.primary)
                                    : AnyShapeStyle(.red)
                            )
                    }
                    // Une vue, pas un `ShapeStyle` : `listRowBackground`
                    // prend ce qu'elle affiche, pas de quoi le peindre.
                    .listRowBackground(
                        selected?.id == sample.id
                            ? Color.accentColor.opacity(0.12)
                            : Color.clear
                    )
                }
            } header: {
                Text("\(samples.count) relevés")
            }
        }
        .listStyle(.plain)
    }
}

// MARK: - Le résumé chiffré

private struct ProbeChartSummary: View {

    let samples: [ProbeSample]
    let range: ClosedRange<Double>?

    private var latest: ProbeSample? { samples.last }
    private var lowest: ProbeSample? { samples.min { $0.value < $1.value } }
    private var highest: ProbeSample? { samples.max { $0.value < $1.value } }

    var body: some View {
        HStack(spacing: 0) {
            stat("Actuelle", latest, emphasised: true)
            divider
            stat("Minimum", lowest)
            divider
            stat("Maximum", highest)
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 14))
    }

    private var divider: some View {
        Rectangle()
            .fill(.quaternary)
            .frame(width: 1, height: 28)
    }

    private func stat(_ title: String, _ sample: ProbeSample?, emphasised: Bool = false) -> some View {
        VStack(spacing: 3) {
            Text(sample.map { AppFormatters.temperature($0.value) } ?? "—")
                .font(emphasised ? .title2.weight(.semibold) : .title3.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(
                    sample.map { ProbeChartData.isCompliant($0, range) } ?? true
                        ? AnyShapeStyle(.primary)
                        : AnyShapeStyle(.red)
                )
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Ce qu'affiche le curseur : un relevé, sa date, son heure.
private struct ProbeChartReadout: View {

    let sample: ProbeSample
    let range: ClosedRange<Double>?
    var humidityRange: ClosedRange<Double>?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(AppFormatters.temperature(sample.value))
                .font(.largeTitle.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(
                    ProbeChartData.isCompliant(sample, range)
                        ? AnyShapeStyle(.primary)
                        : AnyShapeStyle(.red)
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(sample.measuredAt.formatted(date: .complete, time: .omitted))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(sample.measuredAt.formatted(date: .omitted, time: .standard))
                    .font(.subheadline.weight(.medium))
                    .monospacedDigit()
            }

            Spacer()

            if let humidity = sample.humidity {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(String(format: "%.0f %%", humidity))
                        .font(.title3.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(
                            humidityRange.map { $0.contains(humidity) } ?? true
                                ? AnyShapeStyle(.primary)
                                : AnyShapeStyle(.red)
                        )
                    Text("Humidité")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if !ProbeChartData.isCompliant(sample, range) {
                Label("Hors plage", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.red)
                    .labelStyle(.iconOnly)
            }
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 14))
    }
}

// MARK: - La courbe elle-même

private struct ProbeChartCanvas: View {

    let samples: [ProbeSample]
    let range: ClosedRange<Double>?
    let window: ProbeChartWindow
    @Binding var selection: Date?
    let showsPoints: Bool

    var body: some View {
        Chart {
            if let range {
                RectangleMark(
                    yStart: .value("Minimum admis", range.lowerBound),
                    yEnd: .value("Maximum admis", range.upperBound)
                )
                .foregroundStyle(.green.opacity(0.12))
            }

            ForEach(samples) { sample in
                AreaMark(
                    x: .value("Heure", sample.measuredAt),
                    y: .value("Température", sample.value)
                )
                .interpolationMethod(.monotone)
                .foregroundStyle(
                    .linearGradient(
                        colors: [.accentColor.opacity(0.28), .accentColor.opacity(0.02)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                LineMark(
                    x: .value("Heure", sample.measuredAt),
                    y: .value("Température", sample.value)
                )
                .interpolationMethod(.monotone)
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
                .foregroundStyle(Color.accentColor)
            }

            // Les points ne sont dessinés que quand ils restent lisibles.
            // Au-delà, ils forment une bande continue qui masque la courbe,
            // et le rendu s'effondre : une semaine à une mesure par minute,
            // ce sont dix mille points.
            if showsPoints {
                ForEach(samples) { sample in
                    PointMark(
                        x: .value("Heure", sample.measuredAt),
                        y: .value("Température", sample.value)
                    )
                    .symbolSize(ProbeChartData.isCompliant(sample, range) ? 18 : 56)
                    .foregroundStyle(
                        ProbeChartData.isCompliant(sample, range)
                            ? AnyShapeStyle(Color.accentColor)
                            : AnyShapeStyle(.red)
                    )
                }
            } else {
                // Même quand on renonce aux points, les écarts restent
                // marqués : c'est ce qu'on vient chercher.
                ForEach(samples.filter { !ProbeChartData.isCompliant($0, range) }) { sample in
                    PointMark(
                        x: .value("Heure", sample.measuredAt),
                        y: .value("Température", sample.value)
                    )
                    .symbolSize(44)
                    .foregroundStyle(.red)
                }
            }

            if let selection, let sample = ProbeChartData.nearest(to: selection, in: samples) {
                RuleMark(x: .value("Pointé", sample.measuredAt))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .foregroundStyle(.secondary)

                PointMark(
                    x: .value("Pointé", sample.measuredAt),
                    y: .value("Température", sample.value)
                )
                .symbolSize(170)
                .foregroundStyle(.background)

                PointMark(
                    x: .value("Pointé", sample.measuredAt),
                    y: .value("Température", sample.value)
                )
                .symbolSize(90)
                .foregroundStyle(Color.accentColor)
            }
        }
        .chartYScale(domain: ProbeChartData.verticalDomain(samples: samples, range: range))
        .chartXSelection(value: $selection)
        .chartXAxis {
            AxisMarks(values: .stride(by: window.axisStride.0, count: window.axisStride.1)) {
                AxisGridLine()
                AxisValueLabel(format: window == .week
                               ? .dateTime.weekday(.abbreviated)
                               : .dateTime.hour().minute())
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let celsius = value.as(Double.self) {
                        Text(AppFormatters.temperature(celsius))
                    }
                }
            }
        }
    }
}

/// La courbe d'humidité : même grammaire, autre grandeur.
///
/// Volontairement plus basse et sans points : l'humidité d'une étuve se lit
/// comme une tendance, pas comme une suite de relevés. Ce qui compte est de
/// voir quand elle décroche, et la bande de conformité le montre seule.
private struct ProbeHumidityCanvas: View {

    let samples: [ProbeSample]
    let range: ClosedRange<Double>?
    let window: ProbeChartWindow
    @Binding var selection: Date?

    private var points: [ProbeSample] {
        samples.filter { $0.humidity != nil }
    }

    var body: some View {
        Chart {
            if let range {
                RectangleMark(
                    yStart: .value("Minimum admis", range.lowerBound),
                    yEnd: .value("Maximum admis", range.upperBound)
                )
                .foregroundStyle(.teal.opacity(0.14))
            }

            ForEach(points) { sample in
                LineMark(
                    x: .value("Heure", sample.measuredAt),
                    y: .value("Humidité", sample.humidity ?? 0)
                )
                .interpolationMethod(.monotone)
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
                .foregroundStyle(.teal)
            }

            ForEach(points.filter { sample in
                guard let range, let humidity = sample.humidity else { return false }
                return !range.contains(humidity)
            }) { sample in
                PointMark(
                    x: .value("Heure", sample.measuredAt),
                    y: .value("Humidité", sample.humidity ?? 0)
                )
                .symbolSize(40)
                .foregroundStyle(.red)
            }

            if let selection,
               let sample = ProbeChartData.nearest(to: selection, in: points),
               let humidity = sample.humidity {
                RuleMark(x: .value("Pointé", sample.measuredAt))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .foregroundStyle(.secondary)

                PointMark(
                    x: .value("Pointé", sample.measuredAt),
                    y: .value("Humidité", humidity)
                )
                .symbolSize(110)
                .foregroundStyle(.background)

                PointMark(
                    x: .value("Pointé", sample.measuredAt),
                    y: .value("Humidité", humidity)
                )
                .symbolSize(60)
                .foregroundStyle(.teal)
            }
        }
        .chartYScale(domain: ProbeChartData.humidityDomain(samples: points, range: range))
        .chartXSelection(value: $selection)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let percent = value.as(Double.self) {
                        Text(String(format: "%.0f %%", percent))
                    }
                }
            }
        }
    }
}

// MARK: - Calculs partagés

enum ProbeChartData {

    static func samples(of probe: TemperatureProbe, within window: ProbeChartWindow)
        -> [ProbeSample] {

        let since = Date.now.addingTimeInterval(-window.duration)
        return probe.samples
            .filter { $0.isUsable && $0.measuredAt >= since }
            .sorted { $0.measuredAt < $1.measuredAt }
    }

    static func isCompliant(_ sample: ProbeSample, _ range: ClosedRange<Double>?) -> Bool {
        guard let range else { return true }
        return range.contains(sample.value)
    }

    /// Le relevé le plus proche de l'abscisse pointée.
    static func nearest(to date: Date?, in samples: [ProbeSample]) -> ProbeSample? {
        guard let date, !samples.isEmpty else { return nil }
        return samples.min {
            abs($0.measuredAt.timeIntervalSince(date)) < abs($1.measuredAt.timeIntervalSince(date))
        }
    }

    /// L'échelle de l'humidité, bornée à 0–100 : au-delà, la grandeur
    /// n'existe pas, et une marge qui déborderait ferait croire le contraire.
    static func humidityDomain(samples: [ProbeSample], range: ClosedRange<Double>?)
        -> ClosedRange<Double> {

        let values = samples.compactMap(\.humidity)
        var low = values.min() ?? 40
        var high = values.max() ?? 80

        if let range {
            low = Swift.min(low, range.lowerBound)
            high = Swift.max(high, range.upperBound)
        }

        let margin = Swift.max(3, (high - low) * 0.18)
        return Swift.max(0, low - margin)...Swift.min(100, high + margin)
    }

    /// L'échelle verticale : les données ET la plage admise, avec une marge.
    ///
    /// Jamais ancrée à zéro. Sur un congélateur à −20 °C, un axe partant de
    /// zéro tasserait toute la courbe sur un dixième de la hauteur, et un
    /// écart de trois degrés deviendrait invisible — c'est-à-dire exactement
    /// le contraire de ce qu'on demande à ce graphique.
    static func verticalDomain(samples: [ProbeSample], range: ClosedRange<Double>?)
        -> ClosedRange<Double> {

        var low = samples.map(\.value).min() ?? 0
        var high = samples.map(\.value).max() ?? 4

        if let range {
            low = Swift.min(low, range.lowerBound)
            high = Swift.max(high, range.upperBound)
        }

        let margin = Swift.max(1, (high - low) * 0.15)
        return (low - margin)...(high + margin)
    }
}
