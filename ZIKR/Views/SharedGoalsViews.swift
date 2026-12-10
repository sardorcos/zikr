import SwiftUI

/// "Shared goals" section of the List tab.
struct SharedGoalsSection: View {
    @Environment(AppStore.self) private var store
    @State private var goalsStore = SharedGoalsStore.shared
    @State private var creating = false
    @State private var opened: SharedGoal?

    var body: some View {
        Section {
            ForEach(goalsStore.goals) { goal in
                Button { opened = goal } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle().stroke(Color.zBeadDim, lineWidth: 4)
                            Circle().trim(from: 0, to: goal.fraction)
                                .stroke(goal.done ? Color.zAccent : Color.zPrimary, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                        }
                        .frame(width: 28, height: 28)
                        .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(goal.title).font(.body.weight(.medium)).foregroundStyle(.primary)
                            Text("\(store.num(goal.total)) / \(store.num(goal.target)) · \(store.p("unit.people", goal.participants))")
                                .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                        }
                        Spacer()
                        if goal.done { Image(systemName: "checkmark.seal.fill").foregroundStyle(Color.zAccentText) }
                    }
                }
            }
            Button { creating = true } label: {
                Label(store.t("goals.create"), systemImage: "person.2.badge.plus")
            }
        } header: {
            Text(store.t("goals.title"))
        } footer: {
            Text(goalsStore.lastError == "account" ? store.t("goals.noAccount") : store.t("goals.footer"))
        }
        // CloudKit is contacted only once the person has goals (or creates one), never just for showing the list.
        .task { if !goalsStore.goals.isEmpty { await goalsStore.refresh() } }
        .sheet(isPresented: $creating) { CreateSharedGoalSheet().storeAlert() }
        .sheet(item: $opened) { goal in SharedGoalView(goalID: goal.id).storeAlert() }
    }
}

struct CreateSharedGoalSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var target = "1000"
    @State private var working = false
    @State private var link: URL?
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(store.t("goals.namePlaceholder"), text: $title)
                    NumberField(title: store.t("goals.target"), text: $target)
                } footer: {
                    Text(store.t("goals.createFooter"))
                }
                if let link {
                    Section {
                        ShareLink(item: link) { Label(store.t("goals.invite"), systemImage: "square.and.arrow.up") }
                    } footer: {
                        Text(store.t("goals.inviteFooter"))
                    }
                }
                if let errorText { Label(errorText, systemImage: "exclamationmark.circle").foregroundStyle(.red) }
            }
            .navigationTitle(store.t("goals.create"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(store.t(link == nil ? "common.cancel" : "common.done")) { dismiss() } }
                if link == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(store.t("goals.createButton")) { create() }
                            .disabled(working || title.trimmingCharacters(in: .whitespaces).isEmpty || Int(target) == nil)
                    }
                }
            }
        }
    }

    private func create() {
        guard let goal = Int(target), (1...Limits.maxValue).contains(goal) else {
            errorText = store.t("error.goalOutOfRange")
            return
        }
        let clean = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Limits.titleLength))
        working = true
        Task {
            do {
                link = try await SharedGoalsStore.shared.create(title: clean, target: goal)
                errorText = nil
            } catch {
                errorText = store.t("goals.failed")
            }
            working = false
        }
    }
}

/// Counting toward a shared goal.
struct SharedGoalView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var goalsStore = SharedGoalsStore.shared
    let goalID: String
    @State private var link: URL?
    @State private var confirmRemove = false

    var body: some View {
        NavigationStack {
            if let goal = goalsStore.goals.first(where: { $0.id == goalID }) {
                VStack(spacing: 20) {
                    Button {
                        goalsStore.add(1, to: goal)
                        if store.data.settings.haptics { store.haptics.play(.counted) }
                    } label: {
                        ZStack {
                            Circle().stroke(Color.zBeadDim, lineWidth: 14)
                            Circle().trim(from: 0, to: goal.fraction)
                                .stroke(goal.done ? Color.zAccent : Color.zPrimary, style: StrokeStyle(lineWidth: 14, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .animation(.snappy, value: goal.total)
                            VStack(spacing: 4) {
                                Text(store.num(goal.total))
                                    .font(.system(size: 60, weight: .medium, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(Color.zPrimary)
                                    .minimumScaleFactor(0.4)
                                    .lineLimit(1)
                                    .contentTransition(.numericText(value: Double(goal.total)))
                                Text(store.f("face.outOf", store.num(goal.target))).font(.subheadline).foregroundStyle(.secondary)
                            }
                            .padding(30)
                        }
                        .frame(maxWidth: 300, maxHeight: 300)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(goal.title)
                    .accessibilityValue(store.f("face.a11yValueOf", store.num(goal.total), store.num(goal.target)))
                    .accessibilityHint(store.t("face.a11yHint"))

                    HStack(spacing: 24) {
                        VStack {
                            Text(store.num(goalsStore.mine[goal.id] ?? 0)).font(.title3.weight(.semibold)).monospacedDigit()
                            Text(store.t("goals.mine")).font(.caption).foregroundStyle(.secondary)
                        }
                        VStack {
                            Text(store.num(goal.participants)).font(.title3.weight(.semibold)).monospacedDigit()
                            Text(store.t("goals.participants")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if (goalsStore.pending[goal.id] ?? 0) > 0 {
                        Label(store.t("goals.sending"), systemImage: "icloud.and.arrow.up").font(.footnote).foregroundStyle(.secondary)
                    }
                    if let link {
                        ShareLink(item: link) { Label(store.t("goals.invite"), systemImage: "person.badge.plus") }
                            .buttonStyle(.bordered)
                    }
                    Spacer()
                }
                .padding(24)
                .navigationTitle(goal.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button(store.t("common.done")) { dismiss() } }
                    ToolbarItem(placement: .topBarLeading) {
                        Button(role: .destructive) { confirmRemove = true } label: {
                            Image(systemName: goal.isOwner ? "trash" : "rectangle.portrait.and.arrow.right")
                        }
                        .accessibilityLabel(store.t(goal.isOwner ? "goals.delete" : "goals.leave"))
                    }
                }
                .task {
                    link = try? await goalsStore.link(for: goal)
                    await goalsStore.refresh()
                }
                .onDisappear { Task { await goalsStore.flush() } }
                .confirmationDialog(store.t(goal.isOwner ? "goals.deleteConfirm" : "goals.leaveConfirm"),
                                    isPresented: $confirmRemove, titleVisibility: .visible) {
                    Button(store.t(goal.isOwner ? "goals.delete" : "goals.leave"), role: .destructive) {
                        Task { await goalsStore.remove(goal); dismiss() }
                    }
                    Button(store.t("common.cancel"), role: .cancel) {}
                }
            } else {
                ContentUnavailableView(store.t("goals.missing"), systemImage: "person.2.slash")
            }
        }
    }
}
