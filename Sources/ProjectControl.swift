import Foundation

enum ProjectStatus: String, CaseIterable, Codable {
    case inquiry = "Anfrage", offered = "Angebot", accepted = "Angenommen", active = "Laufend", invoiced = "Abgerechnet", closed = "Abgeschlossen"

    func label(in locale: Locale) -> String {
        let entry: (key: String, english: String)
        switch self {
        case .inquiry: entry = ("inquiry", "Inquiry")
        case .offered: entry = ("offered", "Proposal")
        case .accepted: entry = ("accepted", "Accepted")
        case .active: entry = ("active", "In progress")
        case .invoiced: entry = ("invoiced", "Invoiced")
        case .closed: entry = ("closed", "Closed")
        }
        let fallback = locale.language.languageCode?.identifier == "de" ? rawValue : entry.english
        return AppLanguage.text("project.status." + entry.key, fallback: fallback, locale: locale)
    }
}

struct CostBudget: Codable {
    struct PhaseBudget: Identifiable, Codable {
        let phase: Phase
        let sales: Decimal
        var id: UUID { phase.id }
    }
    let phases: [PhaseBudget]
    var externalPlans: [ProjectExternalCost]?
    init(_ estimate: Estimate) {
        externalPlans = (estimate.externalCosts ?? []).filter { $0.planned != nil }
        let sales = estimate.calculate().phases
        phases = estimate.billablePhases.map { PhaseBudget(phase: $0, sales: sales[$0.id] ?? 0) }
    }
    init(phases: [PhaseBudget]) { self.phases = phases }
}

struct SupplierBooking: Codable {
    var supplier = ""
    var reference = ""
    var amount: Decimal = 0
    var phaseID: UUID?
    var lineID: UUID?
    var invoiceDate: Date?
    var externalCostID: UUID?
    var billAtCost: Bool?
}

struct ProjectFile: Identifiable, Codable {
    enum Kind: String, Codable { case sent = "Sent invoice", supplier = "Supplier invoice", proposal = "Sent proposal" }
    var id = UUID()
    let kind: Kind
    let name: String
    let data: Data
    var accepted: Date?
    var booking: SupplierBooking?
    var proposalNet: Decimal?
    var markedUnsent: Bool?
    var sentOn: Date?
}

struct TimeRecord: Identifiable, Codable {
    var id = UUID()
    var date = Date()
    var phaseID: UUID?
    var lineID: UUID?
    var days: Decimal = 1
    var rate: Decimal = 0
}

struct ProjectExternalCost: Identifiable, Codable, Equatable {
    var id = UUID()
    var title = ""
    var phaseID: UUID?
    var planned: Decimal?
    var booked: Decimal?
    var date = Date()
    var reimbursable = false
}

struct CostDifference: Identifiable {
    let id: UUID
    let name: String
    let revenue: Decimal
    let supplier: Decimal
    let internalCost: Decimal
    let db1: Decimal
    let db2: Decimal
}

struct CostComparison {
    var differences: [CostDifference] = []

    mutating func explain(_ id: UUID, _ name: String, external: Decimal = 0, internalCost: Decimal = 0, sales: Decimal = 0) {
        let db1 = sales - external
        guard sales != 0 || external != 0 || internalCost != 0 else { return }
        differences.append(CostDifference(id: id, name: name, revenue: sales, supplier: external, internalCost: internalCost, db1: db1, db2: db1 - internalCost))
    }

    var planned = Totals()
    var actual = Totals()
    var forecast = Totals()
}

extension Entry {
    var externalCost: Bool { pricing == .crew || pricing == .expense }
}

extension Estimate {
    var budget: CostBudget? {
        if let saved = documents?.first(where: { $0.id == acceptedProposalID })?.costBudget { return saved }
        return manualBudget
    }
    var controlPhases: [Phase] {
        var rows = budget?.phases.map(\.phase) ?? []
        // Keep links made in earlier versions where an accepted calculation could still be edited.
        let recordedDraftLines: [Phase] = calculationLocked ? phases.compactMap { phase in
            var recorded = phase
            recorded.entries = phase.entries.filter { hasActivity(on: $0.id) }
            return recorded.entries.isEmpty && !hasActivity(in: phase.id) ? nil : recorded
        } : []
        for phase in billablePhases + approvedChanges.map(\.phase) + recordedDraftLines {
            if let index = rows.firstIndex(where: { $0.id == phase.id }) {
                let plannedIDs = Set(rows[index].entries.map(\.id))
                rows[index].entries += phase.entries.filter { !plannedIDs.contains($0.id) }
            } else {
                rows.append(phase)
            }
        }
        return rows
    }
    func hasActivity(in phaseID: UUID) -> Bool {
        (externalCosts ?? []).contains { $0.phaseID == phaseID } ||
        (files ?? []).contains { $0.booking?.phaseID == phaseID } ||
        (timeRecords ?? []).contains { $0.phaseID == phaseID } ||
        (budget?.phases ?? []).contains { $0.id == phaseID }
    }
    func hasActivity(on lineID: UUID) -> Bool {
        (files ?? []).contains { $0.booking?.lineID == lineID } ||
        (timeRecords ?? []).contains { $0.lineID == lineID } ||
        commitments?[lineID] != nil || completedCostLines?.contains(lineID) == true
    }
    var approvedBaseNet: Decimal? {
        documents?.first { $0.id == acceptedProposalID && $0.proposal }?.net ?? acceptedImportedProposal?.proposalNet
    }
    var approvedNet: Decimal? {
        approvedBaseNet.map { $0 + approvedChanges.reduce(0) { $0 + $1.net } }
    }
    var currentBillableNet: Decimal {
        approvedNet ?? (calculate().totals.sales + approvedChanges.reduce(0) { $0 + $1.net })
    }
    var acceptedImportedProposal: ProjectFile? {
        files?.first { $0.id == acceptedProposalID && $0.kind == .proposal }
    }
    var currentStatus: ProjectStatus {
        if let status { return status }
        if acceptedProposalID != nil { return .accepted }
        return documents?.contains { $0.proposal } == true || files?.contains { $0.kind == .proposal } == true ? .offered : .inquiry
    }
    mutating func acceptImportedProposal(_ id: UUID, net: Decimal) throws {
        guard !calculationLocked else { throw LibraryError(description: "A proposal has already been approved. Use a change order for adjustments.") }
        guard let index = files?.firstIndex(where: { $0.id == id && $0.kind == .proposal }),
              net >= 0, net == cents(net) else {
            throw LibraryError(description: "Enter a net fee with up to two decimal places.")
        }
        if currentStatus == .inquiry || currentStatus == .offered { status = .accepted }
        lockedCalculationInputs = calculationInputs
        manualBudget = nil
        files?[index].proposalNet = net
        files?[index].markedUnsent = nil
        files?[index].accepted = .now
        acceptedProposalID = id
    }
    mutating func acceptProposal(_ id: UUID) {
        guard !calculationLocked, let index = documents?.firstIndex(where: { $0.id == id && $0.proposal }) else { return }
        if currentStatus == .inquiry || currentStatus == .offered { status = .accepted }
        lockedCalculationInputs = documents?[index].calculationInputs ?? calculationInputs
        manualBudget = nil
        acceptedProposalID = id
        let now = Date()
        if documents?[index].sentOn == nil { documents?[index].sentOn = now }
        documents?[index].acceptedOn = now
    }
    mutating func setProposalSent(_ id: UUID, isSent: Bool, at date: Date = .now) {
        guard acceptedProposalID != id else { return }
        if let index = documents?.firstIndex(where: { $0.id == id && $0.proposal }) {
            documents?[index].sentOn = isSent ? date : nil
        } else if let index = files?.firstIndex(where: { $0.id == id && $0.kind == .proposal }) {
            files?[index].markedUnsent = isSent ? nil : true
            files?[index].sentOn = isSent ? date : nil
        }
    }
    var linkedExternalCostIDs: Set<UUID> {
        Set((files ?? []).compactMap { $0.booking?.externalCostID })
    }

    // A linked supplier invoice supplies the actual amount for its private estimate.
    var effectiveExternalCosts: [ProjectExternalCost] {
        let bookings = (files ?? []).compactMap(\.booking)
        return (externalCosts ?? []).map { raw in
            guard let source = bookings.first(where: { $0.externalCostID == raw.id }) else { return raw }
            var cost = raw
            cost.booked = source.amount
            cost.reimbursable = source.billAtCost == true
            if let date = source.invoiceDate { cost.date = date }
            return cost
        }
    }

    func costs(for phaseID: UUID?) -> CostComparison {
        let base = budget ?? CostBudget(self)
        let adjustments = approvedChanges.map { CostBudget.PhaseBudget(phase: $0.phase, sales: $0.net) }
        let plan = CostBudget(phases: base.phases + adjustments)
        let selected = plan.phases.filter { phaseID == nil || $0.id == phaseID }
        let plannedIDs = Set(selected.flatMap { $0.phase.entries.map(\.id) })
        let rows = controlPhases.filter { phaseID == nil || $0.id == phaseID }
        let privateIDs = Set((externalCosts ?? []).map(\.id))
        let independentFiles = (files ?? []).filter { $0.booking?.externalCostID.map(privateIDs.contains) != true }
        let invoices = independentFiles.compactMap(\.booking).filter { phaseID == nil || $0.phaseID == phaseID }
        let times = (timeRecords ?? []).filter { phaseID == nil || $0.phaseID == phaseID }
        var value = CostComparison()
        value.planned.sales = selected.reduce(0) { $0 + $1.sales }
        if phaseID == nil, acceptedImportedProposal != nil, let net = approvedNet {
            value.planned.sales = net
        }
        value.actual.sales = value.planned.sales
        value.actual.external = invoices.reduce(0) { $0 + $1.amount }
        value.actual.internalCost = times.reduce(0) { $0 + cents($1.days * $1.rate) }
        value.forecast = value.actual
        var assignedInvoices = Set<UUID>()
        var assignedTime = Set<UUID>()
        for phase in rows {
            for line in phase.entries {
                let planned = cents(line.cost * line.quantity)
                let closed = completedCostLines?.contains(line.id) == true
                if line.externalCost {
                    if plannedIDs.contains(line.id) { value.planned.external += planned }
                    let billed = invoices.filter { $0.lineID == line.id }.reduce(Decimal.zero) { $0 + $1.amount }
                    let expected = commitments?[line.id] ?? planned
                    let remaining = closed ? 0 : max(0, expected - billed)
                    value.forecast.external += remaining
                    assignedInvoices.insert(line.id)
                    value.explain(line.id, phase.name + " · " + (line.name.isEmpty ? line.pricing.rawValue : line.name),
                                  external: billed + remaining - (plannedIDs.contains(line.id) ? planned : 0))
                } else {
                    if plannedIDs.contains(line.id) { value.planned.internalCost += planned }
                    let recorded = times.filter { $0.lineID == line.id }.reduce(Decimal.zero) { $0 + cents($1.days * $1.rate) }
                    let remaining = closed ? 0 : max(0, planned - recorded)
                    value.forecast.internalCost += remaining
                    assignedTime.insert(line.id)
                    value.explain(line.id, phase.name + " · " + (line.name.isEmpty ? line.pricing.rawValue : line.name),
                                  internalCost: recorded + remaining - (plannedIDs.contains(line.id) ? planned : 0))
                }
            }
        }
        for file in independentFiles {
            guard let booking = file.booking, phaseID == nil || booking.phaseID == phaseID else { continue }
            let revenue = booking.billAtCost == true ? booking.amount : 0
            let additionalCost = booking.lineID.map(assignedInvoices.contains) == true ? 0 : booking.amount
            value.actual.sales += revenue
            value.forecast.sales += revenue
            value.explain(file.id, [booking.supplier, booking.reference].joined(separator: " · "), external: additionalCost, sales: revenue)
        }
        for time in times where time.lineID.map(assignedTime.contains) != true {
            value.explain(time.id, time.date.formatted(date: .abbreviated, time: .omitted), internalCost: cents(time.days * time.rate))
        }
        let plannedExtras = (base.externalPlans ?? []).filter { phaseID == nil || $0.phaseID == phaseID }
        let currentExtras = effectiveExternalCosts.filter { phaseID == nil || $0.phaseID == phaseID }
        for id in Set((plannedExtras + currentExtras).map(\.id)).sorted(by: { $0.uuidString < $1.uuidString }) {
            let plan = plannedExtras.first { $0.id == id }
            let current = currentExtras.first { $0.id == id }
            let planned = plan?.planned ?? 0
            let actual = current?.booked ?? 0
            let forecast = current?.booked ?? current?.planned ?? 0
            let revenue = current?.reimbursable == true ? actual : 0
            value.planned.external += planned
            value.actual.external += actual
            value.forecast.external += forecast
            value.actual.sales += revenue
            value.forecast.sales += revenue
            value.explain(id, current?.title ?? plan?.title ?? "", external: forecast - planned, sales: revenue)
        }
        return value
    }

    mutating func book(_ booking: SupplierBooking, fileID: UUID) throws {
        let vendor = booking.supplier.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = booking.reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !vendor.isEmpty, !number.isEmpty, booking.amount > 0, booking.amount == cents(booking.amount),
              let index = files?.firstIndex(where: { $0.id == fileID && $0.kind == .supplier }) else {
            throw LibraryError(description: "Enter a supplier, invoice number, and a positive net amount with up to two decimal places.")
        }
        let billed = invoicedCostIDs
        guard !billed.contains(files?[index].booking?.externalCostID ?? fileID),
              !billed.contains(booking.externalCostID ?? fileID) else {
            throw LibraryError(description: "This cost is on an issued invoice.")
        }
        if let id = booking.externalCostID {
            guard let cost = externalCosts?.first(where: { $0.id == id }), cost.phaseID == booking.phaseID,
                  booking.lineID == nil, !(files ?? []).contains(where: { $0.id != fileID && $0.booking?.externalCostID == id }) else {
                throw LibraryError(description: "Choose an available private cost in this phase.")
            }
        }
        if let lineID = booking.lineID {
            guard let phase = controlPhases.first(where: { $0.id == booking.phaseID }),
                  phase.entries.contains(where: { $0.id == lineID && $0.externalCost }) else {
                throw LibraryError(description: "Select an external cost line from the chosen phase.")
            }
        } else if let phaseID = booking.phaseID, !controlPhases.contains(where: { $0.id == phaseID }) {
            throw LibraryError(description: "The selected production phase is unavailable.")
        }
        for file in files ?? [] where file.id != fileID {
            if let other = file.booking, other.supplier.caseInsensitiveCompare(vendor) == .orderedSame,
               other.reference.caseInsensitiveCompare(number) == .orderedSame {
                throw LibraryError(description: "This supplier invoice is already booked to the project.")
            }
        }
        var cleaned = booking
        cleaned.supplier = vendor
        cleaned.reference = number
        files?[index].booking = cleaned
    }
}

enum AdministratorDocument: Hashable, Codable {
    case exported(UUID)
    case imported(UUID)
    case issued(UUID)

    var id: UUID {
        switch self {
        case .exported(let id), .imported(let id), .issued(let id): id
        }
    }
}

struct AdministratorDocumentState: Codable, Equatable {
    let sent: Bool
    let sentOn: Date?
    let accepted: Bool
    let acceptedOn: Date?
}

enum AdministratorAction: String, Codable {
    case dates = "Correct document status"
    case reopenSent = "Revoke approval and return to Sent"
    case reopenDraft = "Revoke approval and return to Draft"
    case createRevision = "Create proposal revision"
    case saveRevision = "Save proposal revision"
}

struct AdministratorHistoryEntry: Identifiable, Codable {
    var id = UUID()
    let date: Date
    let document: AdministratorDocument
    let action: AdministratorAction
    let reason: String
    let before: AdministratorDocumentState
    let after: AdministratorDocumentState
    var revisionID: UUID?
    var previousRevisionNet: Decimal?
    var revisionNet: Decimal?
}

struct AdministratorProposalRevision: Identifiable, Codable {
    var id = UUID()
    let source: AdministratorDocument
    var version = UUID()
    var calculation: CalculationInputs
    var drafts: [String: DocumentDraft]?
    var numbers: [String: String]?
    var documents: [ExportedDocument] = []
}

enum AdministratorChange {
    case dates(sent: Bool, sentOn: Date?, acceptedOn: Date?)
    case reopen(asSent: Bool)
    case createRevision
    case saveRevision(AdministratorProposalRevision, previousVersion: UUID)

    var action: AdministratorAction {
        switch self {
        case .dates: .dates
        case .reopen(let asSent): asSent ? .reopenSent : .reopenDraft
        case .createRevision: .createRevision
        case .saveRevision: .saveRevision
        }
    }
}

extension Estimate {
    /// Historical exports and imports may establish a billing dependency before a ledger entry exists.
    var hasInvoicesDependingOnApproval: Bool {
        let issued = issuedInvoices ?? []
        let corrected = Set(issued.compactMap(\.correctionOf))
        if issued.contains(where: { $0.correctionOf == nil && !corrected.contains($0.id) }) { return true }
        let recorded = Set(issued.compactMap(\.sourceFileID))
        return (documents ?? []).contains {
            !$0.proposal && !recorded.contains($0.id) && ($0.sentOn != nil || $0.milestoneID != nil)
        } || (files ?? []).contains {
            $0.kind == .sent && $0.markedUnsent != true && !recorded.contains($0.id)
        }
    }

    func administratorState(for record: AdministratorDocument) -> AdministratorDocumentState? {
        switch record {
        case .exported(let id):
            guard let item = documents?.first(where: { $0.id == id }) else { return nil }
            return AdministratorDocumentState(sent: item.sentOn != nil, sentOn: item.sentOn,
                accepted: item.proposal ? acceptedProposalID == id : item.acceptedOn != nil, acceptedOn: item.acceptedOn)
        case .imported(let id):
            guard let item = files?.first(where: { $0.id == id }), item.kind != .supplier else { return nil }
            return AdministratorDocumentState(sent: item.markedUnsent != true, sentOn: item.sentOn,
                accepted: item.kind == .proposal ? acceptedProposalID == id : item.accepted != nil, acceptedOn: item.accepted)
        case .issued(let id):
            guard let item = issuedInvoices?.first(where: { $0.id == id }) else { return nil }
            return AdministratorDocumentState(sent: item.sentOn != nil, sentOn: item.sentOn,
                accepted: item.acceptedOn != nil, acceptedOn: item.acceptedOn)
        }
    }

    mutating func applyAdministratorChange(_ change: AdministratorChange, to record: AdministratorDocument,
                                           expected: AdministratorDocumentState, reason: String, now: Date = .now) throws {
        let reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty else { throw LibraryError(description: "Enter a reason for this change.") }
        guard let before = administratorState(for: record), before == expected else {
            throw LibraryError(description: "The document changed. Open the administrator controls again.")
        }
        let isProposal = documents?.contains { $0.id == record.id && $0.proposal } == true ||
            files?.contains { $0.id == record.id && $0.kind == .proposal } == true
        var revisionID: UUID?
        var priorNet: Decimal?
        var revisionNet: Decimal?
        switch change {
        case let .dates(sent, sentOn, acceptedOn):
            let day = Calendar.current.startOfDay(for:)
            let sentDate = sent ? sentOn : nil
            let acceptance = isProposal ? before.acceptedOn : acceptedOn
            guard (sent == (sentDate != nil)),
                  sent || acceptedOn == nil,
                  !isProposal || (acceptedOn == nil && (sent || !before.accepted)),
                  acceptance.map({ accepted in sentDate.map { day(accepted) >= day($0) } ?? false }) ?? true else {
                throw LibraryError(description: "Check the document status and dates.")
            }
            setAdministratorDates(for: record, sent: sent, sentOn: sentDate, acceptedOn: acceptedOn, isProposal: isProposal)
        case .reopen(let asSent):
            guard isProposal, acceptedProposalID == record.id, !hasInvoicesDependingOnApproval else {
                throw LibraryError(description: "This proposal still has invoices that depend on its approval.")
            }
            let proposalDate = before.sentOn ?? documents?.first(where: { $0.id == record.id })?.date ?? now
            let previousStatus = currentStatus
            restoreCalculation(calculationBasis)
            acceptedProposalID = nil
            lockedCalculationInputs = nil
            manualBudget = nil
            if [.accepted, .offered, .inquiry, .invoiced].contains(previousStatus) { status = asSent ? .offered : .inquiry }
            setAdministratorDates(for: record, sent: asSent, sentOn: asSent ? proposalDate : nil,
                                      acceptedOn: nil, isProposal: true, clearProposalAcceptance: true)
            // Expose exported revisions for ordinary approval once the old billing basis is released.
            let exported = (administratorRevisions ?? []).filter { $0.source == record }.flatMap(\.documents)
            let currentIDs = Set((documents ?? []).map(\.id))
            if !exported.isEmpty { documents = (documents ?? []) + exported.filter { !currentIDs.contains($0.id) } }
        case .createRevision:
            guard isProposal, acceptedProposalID == record.id, hasInvoicesDependingOnApproval,
                  !(administratorRevisions ?? []).contains(where: { $0.source == record }) else {
                throw LibraryError(description: "A proposal revision is already available or the approval can be reopened.")
            }
            let revision = AdministratorProposalRevision(source: record, calculation: calculationBasis, drafts: documentDrafts, numbers: documentNumbers)
            revisionID = revision.id
            administratorRevisions = (administratorRevisions ?? []) + [revision]
        case let .saveRevision(revision, previousVersion):
            guard isProposal, acceptedProposalID == record.id, revision.source == record,
                  let index = administratorRevisions?.firstIndex(where: { $0.id == revision.id }),
                  let previous = administratorRevisions?[index], previous.version == previousVersion,
                  revision.documents.allSatisfy(\.proposal),
                  revision.documents.starts(with: previous.documents, by: { $0.id == $1.id }) else {
                throw LibraryError(description: "The proposal revision changed. Open it again before saving.")
            }
            let addedExports = revision.documents.dropFirst(previous.documents.count)
            let existingIDs = Set((documents ?? []).map(\.id) + (administratorRevisions ?? []).flatMap { $0.documents.map(\.id) })
            guard Set(addedExports.map(\.id)).count == addedExports.count,
                  addedExports.allSatisfy({ !existingIDs.contains($0.id) }) else {
                throw LibraryError(description: "The proposal revision changed. Open it again before saving.")
            }
            var updated = revision
            updated.documents = previous.documents + addedExports
            updated.version = UUID()
            revisionID = updated.id
            priorNet = revisionDraft(previous).calculate().totals.sales
            revisionNet = revisionDraft(updated).calculate().totals.sales
            administratorRevisions?[index] = updated
        }
        guard let after = administratorState(for: record) else {
            throw LibraryError(description: "The document changed. Open the administrator controls again.")
        }
        if case .dates = change, before == after {
            throw LibraryError(description: "There are no status changes to save.")
        }
        let entry = AdministratorHistoryEntry(date: now, document: record, action: change.action, reason: reason,
                                              before: before, after: after, revisionID: revisionID,
                                              previousRevisionNet: priorNet, revisionNet: revisionNet)
        administratorHistory = (administratorHistory ?? []) + [entry]
    }

    private mutating func setAdministratorDates(for record: AdministratorDocument, sent: Bool, sentOn: Date?,
                                                 acceptedOn: Date?, isProposal: Bool,
                                                 clearProposalAcceptance: Bool = false) {
        switch record {
        case .exported(let id):
            guard let index = documents?.firstIndex(where: { $0.id == id }) else { return }
            documents?[index].sentOn = sent ? sentOn : nil
            if !isProposal || clearProposalAcceptance { documents?[index].acceptedOn = acceptedOn }
        case .imported(let id):
            guard let index = files?.firstIndex(where: { $0.id == id }) else { return }
            files?[index].markedUnsent = sent ? nil : true
            files?[index].sentOn = sent ? sentOn : nil
            if !isProposal || clearProposalAcceptance { files?[index].accepted = acceptedOn }
        case .issued(let id):
            guard let index = issuedInvoices?.firstIndex(where: { $0.id == id }) else { return }
            issuedInvoices?[index].sentOn = sent ? sentOn : nil
            issuedInvoices?[index].acceptedOn = acceptedOn
        }
    }

    mutating func restoreCalculation(_ inputs: CalculationInputs) {
        phases = inputs.phases
        schedule = inputs.schedule
        customTiers = inputs.customTiers
        appliedDayRateName = inputs.appliedDayRateName
        countOverrides = inputs.countOverrides
        projectRebatePercent = inputs.projectRebatePercent
        clientRebatePercent = inputs.clientRebatePercent
    }

    func revisionDraft(_ revision: AdministratorProposalRevision) -> Estimate {
        var draft = Estimate()
        draft.title = title
        draft.projectNumber = projectNumber
        draft.client = client
        draft.clientID = clientID
        draft.clientNumber = clientNumber
        draft.endClientID = endClientID
        draft.proposalContactID = proposalContactID
        draft.purchaseOrder = purchaseOrder
        draft.plannedStart = plannedStart
        draft.plannedEnd = plannedEnd
        draft.restoreCalculation(revision.calculation)
        draft.documentDrafts = revision.drafts
        draft.documentNumbers = revision.numbers
        draft.documents = revision.documents
        let key = seriesKey(invoice: false, milestoneID: nil)
        draft.discardedExportVersions = [key: max(discardedExportVersions?[key] ?? 0,
            ExportNaming.latestVersion(in: proposalExportHistory, invoice: false, milestoneID: nil))]
        return draft
    }
}
