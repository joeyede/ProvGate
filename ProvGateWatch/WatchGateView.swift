import SwiftUI

struct WatchGateView: View {
    @Environment(WatchGateModel.self) private var model

    var body: some View {
        @Bindable var model = model
        ScrollView {
            VStack(spacing: 8) {
                statusLine
                Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                    GridRow {
                        WatchGateButton(systemImage: "figure.walk", label: "Pedestrian", action: "pedestrian")
                        WatchGateButton(systemImage: "arrow.up.left.and.arrow.down.right", label: "Full Open", action: "full")
                    }
                    GridRow {
                        WatchGateButton(systemImage: "arrow.left", label: "Left", action: "left", dependsOnSide: true)
                        WatchGateButton(systemImage: "arrow.right", label: "Right", action: "right", dependsOnSide: true)
                    }
                }
                Toggle(isOn: $model.isOutsideView) {
                    Label(model.isOutsideView ? "Outside" : "Inside",
                          systemImage: model.isOutsideView ? "leaf" : "house")
                }
                .disabled(model.sendingAction != nil)
                .padding(.top, 4)

                NavigationLink {
                    WatchSettingsView()
                } label: {
                    Label("Settings", systemImage: "gear")
                }
            }
        }
        .navigationTitle("ProvGate")
        .sensoryFeedback(trigger: model.notice) { _, notice in
            switch notice?.kind {
            case .success: .success
            case .warning: .warning
            case .failure: .error
            case nil: nil
            }
        }
    }

    private var statusLine: some View {
        VStack(spacing: 2) {
            if model.isDryRun {
                Text("DRY RUN")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.orange)
            }
            if let notice = model.notice, notice.kind == .warning {
                Button { model.dismissNotice() } label: {
                    VStack(spacing: 2) {
                        Text(notice.text).foregroundStyle(notice.color)
                        Text("Tap to dismiss").font(.caption2).foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                }
                .buttonStyle(.plain)
            } else if let notice = model.notice {
                Text(notice.text)
                    .foregroundStyle(notice.color)
                    .multilineTextAlignment(.center)
            } else {
                HStack(spacing: 6) {
                    Circle().fill(gateColor).frame(width: 8, height: 8)
                    Text(gateText).foregroundStyle(.secondary)
                }
            }
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, minHeight: 30)
    }

    private var gateText: String {
        if let error = model.statusError { return error }
        switch model.gate {
        case .online:  return "Gate online"
        case .offline: return "Gate offline"
        case .unknown: return model.isChecking ? "Checking gate…" : "Gate status unknown"
        }
    }

    private var gateColor: Color {
        if model.statusError != nil { return .red }
        switch model.gate {
        case .online:  return .green
        case .offline: return .red
        case .unknown: return .gray
        }
    }
}

private extension WatchGateModel.Notice {
    var color: Color {
        switch kind {
        case .success: .green
        case .warning: .orange
        case .failure: .red
        }
    }
}

private struct WatchGateButton: View {
    let systemImage: String
    let label: String
    let action: String
    /// Left and Right swap between inside and outside, so they show which one is set.
    var dependsOnSide = false
    @Environment(WatchGateModel.self) private var model

    private var side: String { model.isOutsideView ? "outside" : "inside" }
    private var fullLabel: String { dependsOnSide ? "\(label) from \(side)" : label }

    var body: some View {
        Button {
            Task { await model.send(action, label: fullLabel) }
        } label: {
            VStack(spacing: 4) {
                if model.sendingAction == action {
                    ProgressView().frame(height: 24)
                } else {
                    Image(systemName: systemImage).font(.title3).frame(height: 24)
                }
                HStack(spacing: 3) {
                    if dependsOnSide {
                        Image(systemName: model.isOutsideView ? "leaf" : "house")
                    }
                    Text(label)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .font(.caption2.weight(.semibold))
            }
            .frame(maxWidth: .infinity, minHeight: 60)
            .background(Color.accentColor)
            .foregroundStyle(.white)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(model.sendingAction != nil)
        .opacity(model.sendingAction == nil || model.sendingAction == action ? 1 : 0.5)
        .accessibilityLabel(fullLabel)
    }
}

private struct WatchSettingsView: View {
    @Environment(WatchGateModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Toggle("Dry run", isOn: $model.isDryRun)
                    .tint(.orange)
                    .disabled(model.sendingAction != nil)
            } footer: {
                Text("Uses test topics. The real gate doesn't move.")
            }
            Button("Log out", role: .destructive) { model.logOut() }
                .disabled(model.sendingAction != nil)
        }
        .navigationTitle("Settings")
        .onChange(of: model.isDryRun) {
            Task { await model.refresh() }
        }
    }
}
