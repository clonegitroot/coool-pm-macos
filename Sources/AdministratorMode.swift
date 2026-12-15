import AppKit
import LocalAuthentication
import SwiftUI

@MainActor
final class AdministratorSession: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var authenticating = false
    @Published var menuError: String?
    private let clock = ContinuousClock()
    private var deadline: ContinuousClock.Instant?
    private var context: LAContext?
    private var ticker: Task<Void, Never>?

    var unlocked: Bool { deadline.map { clock.now < $0 } ?? false }

    var secondsRemaining: Int {
        guard let deadline, unlocked else { return 0 }
        let remaining = clock.now.duration(to: deadline).components
        return Int(remaining.seconds) + (remaining.attoseconds > 0 ? 1 : 0)
    }

    func authenticate() async throws {
        if unlocked { return }
        guard !authenticating else { return }
        let attempt = LAContext()
        attempt.localizedFallbackTitle = ""
        attempt.touchIDAuthenticationAllowableReuseDuration = 0
        guard attempt.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil),
              attempt.biometryType == .touchID else {
            throw LibraryError(description: "Touch ID is unavailable. Check that Touch ID is set up and ready on this Mac.")
        }
        context = attempt
        authenticating = true
        defer {
            if context === attempt {
                context = nil
                authenticating = false
                attempt.invalidate()
            }
        }
        do {
            let passed = try await attempt.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                localizedReason: AppLanguage.currentText("Unlock Administrator Mode in Coool PM."))
            guard passed, context === attempt else {
                throw LibraryError(description: "Administrator authentication was cancelled.")
            }
        } catch {
            if let error = error as? LAError, [.userCancel, .systemCancel, .appCancel].contains(error.code) {
                throw LibraryError(description: "Administrator authentication was cancelled.")
            }
            if context !== attempt { throw LibraryError(description: "Administrator authentication was cancelled.") }
            throw LibraryError(description: "Touch ID did not verify your identity. Try again.")
        }
        renew()
    }

    func requireUnlocked() throws {
        guard unlocked else {
            lock()
            throw LibraryError(description: "Administrator Mode is locked. Unlock it and review the change again.")
        }
    }

    func recordSuccess() {
        if unlocked { renew() }
    }

    func lock() {
        context?.invalidate()
        context = nil
        authenticating = false
        ticker?.cancel()
        ticker = nil
        deadline = nil
        if isActive { isActive = false }
    }

    private func renew() {
        let expiration = clock.now.advanced(by: .seconds(300))
        deadline = expiration
        if !isActive { isActive = true }
        ticker?.cancel()
        ticker = Task { [weak self, clock] in
            do { try await clock.sleep(until: expiration, tolerance: .zero) }
            catch { return }
            if self?.deadline == expiration { self?.lock() }
        }
    }
}

struct AdministratorLifecycle: ViewModifier {
    @ObservedObject var session: AdministratorSession
    let libraryOpen: Bool

    func body(content: Content) -> some View {
        let workspace = NSWorkspace.shared.notificationCenter
        content
            .onChange(of: libraryOpen) { _, open in if !open { session.lock() } }
            .onReceive(workspace.publisher(for: NSWorkspace.willSleepNotification)) { _ in session.lock() }
            .onReceive(workspace.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in session.lock() }
            .onReceive(workspace.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in session.lock() }
            .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))) { _ in session.lock() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in session.lock() }
            .alert("Administrator Mode", isPresented: Binding(get: { session.menuError != nil },
                set: { if !$0 { session.menuError = nil } })) {
                Button("OK") { session.menuError = nil }
            } message: { Text(session.menuError ?? "") }
    }
}

struct AdministratorIndicator: View {
    @ObservedObject var session: AdministratorSession

    var body: some View {
        if session.isActive {
            HStack {
                Label("Administrator Mode", systemImage: "lock.open.fill")
                Spacer()
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(Duration.seconds(session.secondsRemaining).formatted(.time(pattern: .minuteSecond)))
                        .monospacedDigit()
                }
                Button("Lock now") { session.lock() }
            }
            .font(.callout)
            .padding(.horizontal, 16).padding(.vertical, 7)
            .background(.bar)
        }
    }
}

struct AdministratorControls {
    let session: AdministratorSession
    let clients: [Client]
    let freelancers: [Freelancer]
    let commit: (AdministratorDocument, AdministratorDocumentState, AdministratorChange, String) throws -> Estimate
}

private struct AdministratorControlsKey: EnvironmentKey {
    static let defaultValue: AdministratorControls? = nil
}

extension EnvironmentValues {
    var administratorControls: AdministratorControls? {
        get { self[AdministratorControlsKey.self] }
        set { self[AdministratorControlsKey.self] = newValue }
    }
}

struct AdministratorDocumentButton: View {
    @Environment(\.administratorControls) private var controls
    @Environment(\.locale) private var locale
    @State private var showing = false
    let estimate: Estimate
    let document: AdministratorDocument
    let title: String
    var proposal = false

    var body: some View {
        if let controls, let state = estimate.administratorState(for: document), estimate.archivedAt == nil {
            Button("Administrator…", systemImage: "lock.shield") { showing = true }
                .sheet(isPresented: $showing) {
                    AdministratorDocumentEditor(controls: controls, session: controls.session,
                        estimate: estimate, document: document, title: title, proposal: proposal, state: state)
                    .environment(\.locale, locale)
                }
        }
    }
}

private struct AdministratorDocumentEditor: View {
    let controls: AdministratorControls
    @ObservedObject var session: AdministratorSession
    let estimate: Estimate
    let document: AdministratorDocument
    let title: String
    let proposal: Bool
    private let state: AdministratorDocumentState
    @State private var action = AdministratorAction.dates
    @State private var sent: Bool
    @State private var sentOn: Date
    @State private var accepted: Bool
    @State private var acceptedOn: Date
    @State private var reason = ""
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    init(controls: AdministratorControls, session: AdministratorSession, estimate: Estimate, document: AdministratorDocument,
         title: String, proposal: Bool, state: AdministratorDocumentState) {
        self.controls = controls
        self.session = session
        self.estimate = estimate
        self.document = document
        self.title = title
        self.proposal = proposal
        self.state = state
        _sent = State(initialValue: state.sent)
        _sentOn = State(initialValue: state.sentOn ?? .now)
        _accepted = State(initialValue: state.accepted)
        _acceptedOn = State(initialValue: state.acceptedOn ?? .now)
    }

    private var revision: AdministratorProposalRevision? {
        estimate.administratorRevisions?.first { $0.source == document }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Administrator Mode").font(.title2.bold())
            Text(title).foregroundStyle(.secondary)
            Form {
                Picker("Administrator action", selection: $action) {
                    Text("Correct document status").tag(AdministratorAction.dates)
                    if proposal && state.accepted {
                        if !estimate.hasInvoicesDependingOnApproval {
                            Text("Revoke approval and return to Sent").tag(AdministratorAction.reopenSent)
                            Text("Revoke approval and return to Draft").tag(AdministratorAction.reopenDraft)
                        } else if revision == nil {
                            Text("Create proposal revision").tag(AdministratorAction.createRevision)
                        }
                    }
                }
                if action == .dates {
                    Toggle("Sent", isOn: $sent).disabled(proposal && state.accepted)
                        .onChange(of: sent) { _, value in if !value && !proposal { accepted = false } }
                    if sent { DatePicker("Sent date", selection: $sentOn, displayedComponents: .date) }
                    if !proposal {
                        Toggle("Accepted", isOn: $accepted).disabled(!sent)
                        if accepted { DatePicker("Acceptance date", selection: $acceptedOn, displayedComponents: .date) }
                        if state.sent && !sent && state.accepted {
                            Text("Clearing sent status also clears invoice acceptance.").foregroundStyle(.secondary)
                        }
                    }
                } else if action == .createRevision {
                    Text("The original proposal remains the basis for existing invoices. Edit the new revision under Proposal revisions.")
                } else {
                    Text("The approved calculation will reopen for editing. The exported proposal and saved change orders are kept.")
                }
                TextField("Reason for change", text: $reason, axis: .vertical).lineLimit(2...4)
            }.formStyle(.grouped)
            AdministratorHistoryView(entries: (estimate.administratorHistory ?? []).filter { $0.document == document })
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Button("Close") { dismiss() }
                Spacer()
                if session.isActive {
                    Button("Apply administrator change", action: commit)
                        .disabled(reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("Unlock Administrator Mode…") {
                        Task {
                            do { try await session.authenticate(); error = nil }
                            catch { self.error = error.localizedDescription }
                        }
                    }.disabled(session.authenticating)
                }
            }
        }.padding(22).frame(width: 650).frame(minHeight: 420)
    }

    private func commit() {
        do {
            let change: AdministratorChange
            switch action {
            case .dates: change = .dates(sent: sent, sentOn: sent ? sentOn : nil, acceptedOn: !proposal && sent && accepted ? acceptedOn : nil)
            case .reopenSent, .reopenDraft: change = .reopen(asSent: action == .reopenSent)
            case .createRevision: change = .createRevision
            case .saveRevision: return
            }
            _ = try controls.commit(document, state, change, reason)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

private struct AdministratorHistoryView: View {
    @Environment(\.locale) private var locale
    let entries: [AdministratorHistoryEntry]

    var body: some View {
        if !entries.isEmpty {
            DisclosureGroup("Administrator history") {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(entries.reversed()) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(LocalizedStringKey(entry.action.rawValue)).fontWeight(.medium)
                                Text(entry.date.formatted(.dateTime.day().month().year().hour().minute().locale(locale)))
                                Text(entry.reason).textSelection(.enabled)
                                if entry.action == .saveRevision {
                                    LabeledContent("Before", value: money(entry.previousRevisionNet))
                                    LabeledContent("After", value: money(entry.revisionNet))
                                } else {
                                    historyState("Before", entry.before)
                                    historyState("After", entry.after)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.padding(.vertical, 4)
                }.frame(maxHeight: 155)
            }.font(.callout)
        }
    }

    private func money(_ net: Decimal?) -> String {
        net?.formatted(.currency(code: "EUR").locale(locale)) ?? "–"
    }

    private func historyState(_ label: LocalizedStringKey, _ state: AdministratorDocumentState) -> some View {
        let style = Date.FormatStyle.dateTime.day().month().year().locale(locale)
        return LabeledContent(label) {
            VStack(alignment: .trailing) {
                if let date = state.sentOn { Text("Sent: \(date.formatted(style))") }
                else { Text(state.sent ? "Sent" : "Not sent") }
                if let date = state.acceptedOn { Text("Accepted: \(date.formatted(style))") }
                else if state.accepted { Text("Accepted") }
            }
        }
    }
}

struct AdministratorRevisionsView: View {
    @Environment(\.administratorControls) private var controls
    @Environment(\.locale) private var locale
    @Environment(\.usageFeatures) private var features
    @State private var editing: AdministratorProposalRevision?
    let estimate: Estimate

    var body: some View {
        if let controls, let revisions = estimate.administratorRevisions, !revisions.isEmpty {
            GroupBox("Proposal revisions") {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(revisions) { revision in
                        HStack {
                            Text(sourceName(revision.source))
                            Spacer()
                            Button(estimate.acceptedProposalID == revision.source.id ? "Edit revision…" : "View revision…") {
                                editing = revision
                            }
                        }
                    }
                }.padding(8)
            }.sheet(item: $editing) { revision in
                AdministratorRevisionEditor(controls: controls, session: controls.session, source: estimate, revision: revision)
                    .environment(\.locale, locale).environment(\.usageFeatures, features)
            }
        }
    }

    private func sourceName(_ source: AdministratorDocument) -> String {
        estimate.documents?.first { $0.id == source.id }?.filename ??
            estimate.files?.first { $0.id == source.id }?.name ?? source.id.uuidString
    }
}

private struct AdministratorRevisionEditor: View {
    let controls: AdministratorControls
    @ObservedObject var session: AdministratorSession
    let source: Estimate
    @State private var revision: AdministratorProposalRevision
    @State private var draft: Estimate
    @State private var reason = ""
    @State private var error: String?
    @State private var exporting = false
    @State private var hasEdits = false
    @State private var confirmingClose = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.usageFeatures) private var features

    init(controls: AdministratorControls, session: AdministratorSession, source: Estimate, revision: AdministratorProposalRevision) {
        self.controls = controls
        self.session = session
        self.source = source
        _revision = State(initialValue: revision)
        _draft = State(initialValue: source.revisionDraft(revision))
    }

    private var editable: Bool { source.acceptedProposalID == revision.source.id && source.archivedAt == nil }
    private var canSave: Bool {
        session.isActive && !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var edits: Binding<Estimate> {
        Binding(get: { draft }, set: { draft = $0; hasEdits = true })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Proposal revision").font(.title2.bold())
                Spacer()
                Button("Close") {
                    if hasEdits { confirmingClose = true } else { dismiss() }
                }
            }
            Text("The original proposal remains the basis for existing invoices.").foregroundStyle(.secondary)
            if editable {
                SheetView(estimate: edits, clients: controls.clients, freelancers: controls.freelancers,
                    assignProjectNumber: {}, saveDocuments: { _ in }, recordInvoice: { _, _ in }, calculationOnly: true)
                    .environment(\.administratorControls, nil)
                    .disabled(!session.isActive)
                TextField("Reason for change", text: $reason)
            }
            if !revision.documents.isEmpty {
                DisclosureGroup("Revision exports") {
                    ForEach(revision.documents.reversed()) { record in
                        HStack {
                            Text(record.filename)
                            Spacer()
                            Button("Save copy…") { saveCopy(record) }
                        }
                    }
                }
            }
            if let error { Text(error).foregroundStyle(.red).font(.callout) }
            if editable {
                HStack {
                    Spacer()
                    if session.isActive {
                        Button("Save revision") {
                            do { try save(draft) }
                            catch { self.error = error.localizedDescription }
                        }.disabled(!canSave || !hasEdits)
                        Button("Export revision…") { exporting = true }.disabled(!canSave)
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("Unlock Administrator Mode…", action: unlock).disabled(session.authenticating)
                    }
                }
            }
        }
        .padding(22).frame(minWidth: 950, minHeight: 540)
        .interactiveDismissDisabled(hasEdits)
        .confirmationDialog("Discard unsaved revision edits?", isPresented: $confirmingClose) {
            Button("Discard edits", role: .destructive) { dismiss() }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $exporting) {
            VStack(spacing: 0) {
                if !session.isActive {
                    HStack {
                        Button("Close") { exporting = false }
                        Spacer()
                        Button("Unlock Administrator Mode…", action: unlock)
                            .disabled(session.authenticating)
                    }.padding(16)
                    if let error { Text(error).foregroundStyle(.red).padding(.bottom, 8) }
                    Divider()
                }
                DocumentPanel(estimate: edits, clients: controls.clients, saveDocuments: save,
                              recordInvoice: { _, _ in }, fixedKind: true, saveBeforeWritingExport: true)
                    .disabled(!session.isActive)
            }.environment(\.locale, locale).environment(\.usageFeatures, features)
        }
    }

    private func unlock() {
        Task {
            do { try await session.authenticate(); error = nil }
            catch { self.error = error.localizedDescription }
        }
    }

    private func save(_ estimate: Estimate) throws {
        try session.requireUnlocked()
        guard let expected = source.administratorState(for: revision.source) else { return }
        var update = revision
        update.calculation = estimate.calculationInputs
        update.drafts = estimate.documentDrafts
        update.numbers = estimate.documentNumbers
        update.documents = estimate.documents ?? []
        let stored = try controls.commit(revision.source, expected, .saveRevision(update, previousVersion: revision.version), reason)
        guard let current = stored.administratorRevisions?.first(where: { $0.id == revision.id }) else { return }
        revision = current
        draft = stored.revisionDraft(current)
        hasEdits = false
        error = nil
    }

    private func saveCopy(_ document: ExportedDocument) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = document.filename
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try document.data.write(to: url, options: .atomic) }
        catch { self.error = error.localizedDescription }
    }
}
