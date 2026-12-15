import Foundation
import PDFKit

func check(_ condition: Bool, _ message: String) {
    precondition(condition, message)
}

let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }
let key = LibraryKey.generate()
VaultSession.shared.unlock(key)
let db = try ProjectDatabase(url: directory.appendingPathComponent("fixture.sqlite"), vaultKey: key)
let date = Date()
var freelancer = Freelancer(name: "Fictional freelancer", role: "Camera operator", dayRate: 650)
var crewLine = Entry.crew(for: freelancer, locale: Locale(identifier: "en_IE"))
check(crewLine.quantity == 1 && crewLine.rate == 650 && crewLine.cost == 650, "Crew defaults to one day at the library rate")
crewLine.quantity = 1.5
crewLine.rate = 800
var crewEstimate = Estimate()
crewEstimate.phases = [Phase(entries: [crewLine])]
try db.saveFreelancer(freelancer)
let crewProject = try db.insert(Project(id: UUID(), estimate: crewEstimate))
freelancer.dayRate = 900
try db.saveFreelancer(freelancer)
try db.deleteFreelancer(id: freelancer.id)
let storedCrew = try db.project(id: crewProject.id)!.estimate
let storedLine = storedCrew.phases[0].entries[0]
let crewTotals = storedCrew.calculate().totals
check(storedLine.freelancer?.id == freelancer.id && storedLine.freelancer?.name == freelancer.name,
      "Saved crew identity survives changes to the library")
check(crewTotals.sales == 1200 && crewTotals.external == 975 && crewTotals.db1 == 225, "Crew rates feed sales and external costs independently")
check(ClientDocument.fees(for: storedCrew).first?.items == ["Camera operator"], "Client fees include the role without the private contact name")
let proposalLabels: [(Entry.ProposalDisplay?, [String])] = [
    (nil, ["Camera operator"]),
    (.roleOnly, ["Camera operator"]),
    (.roleAndName, ["Camera operator · Fictional freelancer"]),
    (.nameOnly, ["Fictional freelancer"]),
    (.hidden, [])
]
for (display, labels) in proposalLabels {
    var proposal = storedCrew
    proposal.phases[0].entries[0].freelancerProposalDisplay = display
    let restored = try JSONDecoder().decode(Estimate.self, from: JSONEncoder().encode(proposal))
    let fees = ClientDocument.fees(for: restored, forProposal: true)
    check(fees.first?.items == labels && fees.first?.amount == 1200, "Proposal display changes the description while preserving the amount")
    check(ClientDocument.fees(for: restored).first?.items == ["Camera operator"], "Invoice descriptions retain the existing role")
}
var bookedCrew = storedCrew
let crewInvoice = ProjectFile(kind: .supplier, name: "fictional-crew-invoice.txt", data: Data())
bookedCrew.files = [crewInvoice]
try bookedCrew.book(SupplierBooking(supplier: freelancer.name, reference: "TEST-CREW", amount: 700,
                                   phaseID: bookedCrew.phases[0].id, lineID: storedLine.id), fileID: crewInvoice.id)
let crewCosts = bookedCrew.costs(for: nil)
check(crewCosts.actual.external == 700 && crewCosts.forecast.external == 975,
      "A linked supplier invoice contributes actual cost while the unbilled balance stays in the forecast")
let crewArchive = try JSONDecoder().decode(LibraryArchive.self, from: JSONEncoder().encode(db.archive()))
let restoredDB = try ProjectDatabase(url: directory.appendingPathComponent("restore.sqlite"), vaultKey: key)
try restoredDB.replaceLibrary(crewArchive)
let restoredLine = try restoredDB.project(id: crewProject.id)?.estimate.phases.first?.entries.first
check(restoredLine?.freelancer?.id == freelancer.id && restoredLine?.cost == 650, "Backup restore retains the freelancer link and agreed cost")
let oldLine = try JSONDecoder().decode(Entry.self, from: Data("""
{"id":"00000000-0000-0000-0000-000000000001","name":"Crew","pricing":"Crew","quantity":1,"rate":650,"cost":650}
""".utf8))
check(oldLine.freelancer == nil, "Existing crew lines decode without a freelancer reference")

var cumulative = Estimate()
cumulative.schedule = .standard
let optionalPhase = Phase(name: "Optional work", entries: [Entry(quantity: 2), Entry(pricing: .override)], option: .pending)
cumulative.phases = [
    Phase(entries: [Entry(quantity: 2.5), Entry(pricing: .override), Entry(pricing: .crew, quantity: 3)]),
    optionalPhase
]
check(cumulative.changeOrderStartingDays == 2.5, "Only eligible base days count before approval")
cumulative.countOverrides = true
let proposalFile = ProjectFile(kind: .proposal, name: "fixture.pdf", data: Data())
cumulative.files = [proposalFile]
try cumulative.acceptImportedProposal(proposalFile.id, net: 3000)
cumulative.schedule = .unconfigured
cumulative.phases = []
cumulative.countOverrides = false
check(cumulative.changeOrderStartingDays == 3.5 && cumulative.rateTiers == Schedule.standard.tiers,
      "The accepted snapshot supplies the rates and eligible days")

let firstQuote = ChangeOrder.DayRateQuote(startingDays: cumulative.changeOrderStartingDays, addedDays: 1.5, tiers: cumulative.rateTiers)
check(firstQuote.net == 1250 && firstQuote.days(inTier: 0) == 0.5 && firstQuote.days(inTier: 1) == 1,
      "Only the new fraction on each side of the tier boundary is charged")
let quotedOrder = ChangeOrder(sourcePhaseID: nil, title: "Rated work", notes: "", phase: Phase(entries: []),
                              net: firstQuote.net, dayRateQuote: firstQuote)
var convertedOption = optionalPhase
convertedOption.id = UUID()
convertedOption.option = nil
let legacyOption = ChangeOrder(sourcePhaseID: optionalPhase.id, title: "Optional work", notes: "",
                               phase: convertedOption, net: 2000)
let declinedOrder = ChangeOrder(sourcePhaseID: nil, title: "Declined work", notes: "", phase: Phase(entries: []),
                                net: firstQuote.net, dayRateQuote: firstQuote)
cumulative.changeOrders = [quotedOrder, legacyOption, declinedOrder]
cumulative.decideChange(id: declinedOrder.id, status: .declined)
check(cumulative.changeOrderStartingDays == 3.5 && cumulative.currentBillableNet == 3000,
      "Pending and declined changes leave the base days and billable net unchanged")
cumulative.decideChange(id: quotedOrder.id, status: .approved)
let nextQuote = ChangeOrder.DayRateQuote(startingDays: cumulative.changeOrderStartingDays, addedDays: 2, tiers: cumulative.rateTiers)
check(nextQuote.startingDays == 5 && nextQuote.net == 1600 && cumulative.currentBillableNet == 4250,
      "The next quote continues from approved days and billing adds only the saved fee")
cumulative.decideChange(id: legacyOption.id, status: .approved)
let savedCumulative = try JSONDecoder().decode(Estimate.self, from: JSONEncoder().encode(cumulative))
check(savedCumulative.changeOrderStartingDays == 8 && savedCumulative.changeOrders?[1].dayRateQuote == nil,
      "Converted options count their eligible days once and legacy changes decode without a quote")
check(savedCumulative.changeOrders?.first?.dayRateQuote?.startingDays == 3.5 &&
      savedCumulative.changeOrders?.first?.dayRateQuote?.net == 1250 &&
      savedCumulative.approvedBaseNet == 3000 && savedCumulative.currentBillableNet == 6250,
      "Later approvals and persistence preserve the original quote and approved base fee")

func expectAdministratorRejection(_ message: String, _ operation: () throws -> Void) {
    do {
        try operation()
        preconditionFailure(message)
    } catch is LibraryError {
        // The rejected command must also leave its project and administrator history untouched.
    } catch {
        preconditionFailure("Unexpected administrator error: \(error)")
    }
}

var adminEstimate = savedCumulative
let billingDate = Calendar.current.startOfDay(for: date)
let billingFile = InvoiceArtifact(filename: "immutable.pdf", data: Data([1, 2, 3]))
let invoiceFixture = IssuedInvoice(number: "ADMIN-FIXTURE", issueDate: billingDate, dueDate: nil, title: "Test invoice",
    projectName: "Fictional approval", sender: nil, recipient: nil, servicePeriod: "", paymentTerms: "",
    net: 500, vatRate: 0, vat: 0, files: [billingFile], sentOn: billingDate, acceptedOn: billingDate,
    payments: [InvoicePayment(date: billingDate, amount: 25)])
adminEstimate.issuedInvoices = [invoiceFixture]
let adminProject = try db.insert(Project(id: UUID(), estimate: adminEstimate))
let importedRecord = AdministratorDocument.imported(proposalFile.id)
let invoiceRecord = AdministratorDocument.issued(invoiceFixture.id)
let initialApproval = adminEstimate.administratorState(for: importedRecord)!
let initialInvoice = adminEstimate.administratorState(for: invoiceRecord)!

func changeAsAdministrator(_ document: AdministratorDocument, _ expected: AdministratorDocumentState,
                           _ change: AdministratorChange, authorize: () throws -> Void = {}) throws -> Estimate {
    try db.saveAdministratorChange(projectID: adminProject.id, document: document, expected: expected,
                                   change: change, reason: "Fixture correction", authorize: authorize).estimate
}

expectAdministratorRejection("An issued invoice must block direct reopening") {
    _ = try changeAsAdministrator(importedRecord, initialApproval, .reopen(asSent: true))
}
var authorizationChecks = 0
expectAdministratorRejection("A session expiring during save must roll back the document and audit entry") {
    _ = try changeAsAdministrator(importedRecord, initialApproval, .createRevision) {
        authorizationChecks += 1
        if authorizationChecks == 2 { throw LibraryError(description: "Expired test session") }
    }
}
let afterRollback = try db.project(id: adminProject.id)!.estimate
check(afterRollback.administratorHistory == nil && afterRollback.administratorRevisions == nil,
      "Expired authorization rolls back all changes")
let createdRevision = try changeAsAdministrator(importedRecord, initialApproval, .createRevision)
let originalRevision = createdRevision.administratorRevisions!.first!
check(createdRevision.approvedBaseNet == 3000 && originalRevision.calculation.rateTiers == Schedule.standard.tiers,
      "A revision copies the approved calculation and leaves the billing basis intact")
var draftRevision = createdRevision.revisionDraft(originalRevision)
draftRevision.phases[0].entries[0].quantity = 7
var updatedRevision = originalRevision
updatedRevision.calculation = draftRevision.calculationInputs
let revisionExport = ExportedDocument(filename: "revision_v02.docx", data: Data([4, 5, 6]), date: date,
    proposal: true, net: draftRevision.calculate().totals.sales, phaseFees: [], exportVersion: 2,
    calculationInputs: draftRevision.calculationInputs)
updatedRevision.documents = [revisionExport]
let revisionSaved = try changeAsAdministrator(importedRecord, initialApproval,
    .saveRevision(updatedRevision, previousVersion: originalRevision.version))
check(revisionSaved.documents?.contains { $0.id == revisionExport.id } != true &&
      revisionSaved.approvedBaseNet == 3000 && revisionSaved.administratorRevisions?.first?.documents.first?.id == revisionExport.id,
      "Revision exports remain separate from the active billing basis")
expectAdministratorRejection("A stale revision editor must not overwrite the saved revision") {
    _ = try changeAsAdministrator(importedRecord, initialApproval,
        .saveRevision(updatedRevision, previousVersion: originalRevision.version))
}
let clearedInvoice = try changeAsAdministrator(invoiceRecord, initialInvoice,
    .dates(sent: false, sentOn: nil, acceptedOn: nil))
let ledgerInvoice = clearedInvoice.issuedInvoices!.first!
check(ledgerInvoice.sentOn == nil && ledgerInvoice.acceptedOn == nil && ledgerInvoice.paid == 25 &&
      ledgerInvoice.number == invoiceFixture.number && ledgerInvoice.net == 500 &&
      ledgerInvoice.files.first?.data == billingFile.data,
      "Invoice status correction preserves number, payments, amounts and original bytes")
var formerlySentInvoice = ledgerInvoice
formerlySentInvoice.payments = []
check(!clearedInvoice.canUndoIssue(formerlySentInvoice),
      "Clearing dates cannot send a previously sent invoice through the void-before-sending workflow")
expectAdministratorRejection("A stale status editor must not overwrite the corrected dates") {
    _ = try changeAsAdministrator(invoiceRecord, initialInvoice, .dates(sent: true, sentOn: date, acceptedOn: nil))
}
let clearedState = clearedInvoice.administratorState(for: invoiceRecord)!
let restoredInvoice = try changeAsAdministrator(invoiceRecord, clearedState,
    .dates(sent: true, sentOn: billingDate, acceptedOn: billingDate))
check(restoredInvoice.administratorHistory?.last?.before == clearedState &&
      restoredInvoice.administratorHistory?.last?.after == initialInvoice &&
      restoredInvoice.invoiceNetTotal == 500 && restoredInvoice.invoicePaymentsTotal == 25,
      "The administrator audit records both statuses and dates without affecting ledger totals")
let reversal = IssuedInvoice(number: "ADMIN-REVERSAL", issueDate: billingDate, dueDate: nil, title: "Test correction",
    projectName: "Fictional approval", sender: nil, recipient: nil, servicePeriod: "", paymentTerms: "",
    net: -500, vatRate: 0, vat: 0, correctionOf: invoiceFixture.id, correctionReason: "Fixture correction")
var correctedProject = try db.project(id: adminProject.id)!
try correctedProject.estimate.validateInvoice(reversal)
correctedProject.estimate.issuedInvoices?.append(reversal)
try db.save(correctedProject)
let reopenedImport = try changeAsAdministrator(importedRecord, initialApproval, .reopen(asSent: true))
check(!reopenedImport.calculationLocked && reopenedImport.administratorState(for: importedRecord)?.sent == true &&
      reopenedImport.calculationInputs.rateTiers == Schedule.standard.tiers &&
      reopenedImport.documents?.first(where: { $0.id == revisionExport.id })?.data == revisionExport.data &&
      reopenedImport.changeOrders?.first?.dayRateQuote?.net == 1250 &&
      reopenedImport.invoiceNetTotal == 0 && reopenedImport.invoicePaymentsTotal == 25,
      "Reopening after correction restores the snapshot, exposes revision exports and preserves the ledger and quotes")

var exportedFixture = Estimate()
exportedFixture.schedule = .standard
let exportedProposal = ExportedDocument(filename: "approved.docx", data: Data([7, 8, 9]), date: date,
    proposal: true, net: 900, phaseFees: [], calculationInputs: exportedFixture.calculationInputs)
exportedFixture.documents = [exportedProposal]
exportedFixture.acceptProposal(exportedProposal.id)
exportedFixture.schedule = .unconfigured
let exportedRecord = AdministratorDocument.exported(exportedProposal.id)
let approvedState = exportedFixture.administratorState(for: exportedRecord)!
try exportedFixture.applyAdministratorChange(.reopen(asSent: false), to: exportedRecord, expected: approvedState, reason: "Reopen fixture")
check(!exportedFixture.calculationLocked && exportedFixture.currentStatus == .inquiry &&
      exportedFixture.rateTiers == Schedule.standard.tiers && exportedFixture.documents?.first?.data == exportedProposal.data &&
      exportedFixture.administratorHistory?.last?.before.accepted == true &&
      exportedFixture.administratorState(for: exportedRecord)?.sent == false &&
      exportedFixture.canDiscardDraft(exportedFixture.documents!.first!) == false,
      "Reopening an exported approval as Draft restores editability and keeps the original document")

var estimate = Estimate()
estimate.title = "Fictional test production"
estimate.phases = [Phase(name: "Production", entries: [Entry(name: "Service", pricing: .fee, quantity: 1, rate: 500)])]
let phaseID = estimate.phases[0].id
estimate.purchaseOrder = "PO<&-123"
let plan = ProjectExternalCost(title: "Private location allowance", phaseID: phaseID, planned: 80)
estimate.externalCosts = [plan]
estimate.manualBudget = CostBudget(estimate)
let reimbursed = ProjectExternalCost(title: "Archive footage", phaseID: phaseID, booked: 40, date: date, reimbursable: true)
estimate.externalCosts?[0].booked = 95
estimate.externalCosts?.append(reimbursed)
let costs = estimate.costs(for: nil)
check(costs.planned.external == 80 && costs.forecast.external == 135, "Forecast uses the booked value in place of its estimate")
check(costs.actual.external == 135 && costs.forecast.sales == 540 && costs.forecast.db1 == 405, "Reimbursement and absorbed costs")
check(costs.differences.reduce(0) { $0 + $1.db1 } == costs.forecast.db1 - costs.planned.db1, "DB1 drill-down reconciles")
check(costs.differences.reduce(0) { $0 + $1.db2 } == costs.forecast.db2 - costs.planned.db2, "DB2 drill-down reconciles")
check(estimate.costs(for: UUID()).forecast.external == 0, "Phase filter")
// Import a bill for a previously planned and manually booked expense.
var linked = estimate
let source = ProjectFile(kind: .supplier, name: "fictional-receipt.txt", data: Data())
linked.files = [source]
try linked.book(SupplierBooking(supplier: "Studio Supplies", reference: "TEST-3", amount: 105,
                                phaseID: phaseID, invoiceDate: date, externalCostID: plan.id, billAtCost: true), fileID: source.id)
let linkedComparison = linked.costs(for: nil)
check(linkedComparison.actual.external == 145 && linkedComparison.forecast.external == 145 &&
      linkedComparison.planned.external == 80, "Source attachment replaces the manually booked actual and private estimate")
check(linkedComparison.differences.reduce(0) { $0 + $1.db1 } == linkedComparison.forecast.db1 - linkedComparison.planned.db1, "Linked cost variance reconciles")
check(linked.openReimbursements.first(where: { $0.id == plan.id })?.amount == 105, "Linked reimbursement uses supplier bill amount")
let currentYear = Calendar.current.component(.year, from: date)
check(BusinessReport(projects: [Project(id: UUID(), estimate: linked)], year: currentYear).totals.supplierCosts == 145,
      "Business reporting counts each source bill once")
let direct = ProjectFile(kind: .supplier, name: "fictional-direct.txt", data: Data())
linked.files?.append(direct)
try linked.book(SupplierBooking(supplier: "Test Vendor", reference: "TEST-4", amount: 25, invoiceDate: date, billAtCost: true), fileID: direct.id)
check(linked.openReimbursements.contains { $0.id == direct.id && $0.amount == 25 }, "Standalone supplier bill can be passed through")
check(linked.costs(for: nil).actual.external == 170, "Standalone and linked costs coexist")
check(linked.invoiceReconciliationNet == 670, "Reconciliation includes independent and supplier-linked reimbursements")
let fees = ClientDocument.fees(for: estimate)
check(fees.reduce(0) { $0 + $1.amount } == 500, "Private budget excluded from proposal")
let proposal = ClientDocument().contents(project: estimate.title, recipient: nil, fees: fees).blocks.map(\.text).joined()
check(!proposal.contains(plan.title) && !proposal.contains(reimbursed.title), "Private cost descriptions stay out of the proposal")
let project = try db.save(Project(id: UUID(), estimate: estimate))
let milestoneID = UUID()
let items = estimate.openReimbursements
var party = InvoiceParty(name: "Fictional Test Studio", address: "Sample Street 1\n00000 Test City",
                         contact: "Test Desk", email: "test@example.invalid", iban: "DE36000000000000000000")
var electronic = ElectronicParty(party)
electronic.sellerIdentifier = "TEST"
electronic.taxNumber = "TEST"
electronic.phone = "+4900000000"
party.electronicDefaults = electronic
let invoice = IssuedInvoice(number: "TEST-001", issueDate: date, dueDate: date, title: "Test instalment",
                            projectName: estimate.title, sender: party, recipient: party, servicePeriod: "Sample month",
                            paymentTerms: "14 days", net: 290, vatRate: 19, vat: 55.10, milestoneID: milestoneID,
                            buyerReference: "TEST-ROUTE", purchaseOrder: estimate.purchaseOrder, reimbursedCosts: items)
let posted = try db.issueInvoice(projectID: project.id, preferredNumber: invoice.number) { _, _ in invoice }
var ledger = posted.estimate
check(ledger.openReimbursements.isEmpty, "Once-only reimbursement")
check(ledger.effectiveInvoicedTotal(for: milestoneID) == 250, "Reimbursement does not consume a milestone")
check(ledger.invoiceReconciliationNet - ledger.invoiceNetTotal == 250, "Remaining project billing")
var duplicate = invoice
duplicate.id = UUID()
do {
    try ledger.validateInvoice(duplicate)
    preconditionFailure("Duplicate invoice accepted")
} catch {}
let total = BusinessReport(projects: [posted], year: Calendar.current.component(.year, from: date)).totals
check(total.supplierCosts == 135 && total.netInvoiced == 290, "Monthly and annual reports use booked costs")
// The earnings chart keeps planned milestones in their original year and subtracts issued service fees.
let reportCalendar = Calendar(identifier: .gregorian)
func reportDate(_ year: Int, _ month: Int) -> Date {
    reportCalendar.date(from: DateComponents(year: year, month: month, day: 15))!
}
var forecast = estimate
forecast.plannedStart = reportDate(2030, 11)
forecast.plannedEnd = reportDate(2031, 2)
let billing = BillingSchedule(stages: [
    BillingMilestone(id: milestoneID, percent: 50, name: "Project start"),
    BillingMilestone(percent: 50, name: "Delivery")
])
forecast.billing = billing
func earnings(_ estimate: Estimate, year: Int, today: Date = reportDate(2031, 1)) -> BusinessEarningsTrend {
    BusinessEarningsTrend(projects: [Project(id: posted.id, estimate: estimate)], year: year,
                          calendar: reportCalendar, today: today)
}
check(earnings(forecast, year: 2030).expected[10] == 250, "First instalment is planned in November")
check(earnings(forecast, year: 2031).expected[1] == 250, "Final instalment is planned in February of the next year")
let issuedMilestone = IssuedInvoice(number: "TEST-FORECAST", issueDate: reportDate(2030, 12), dueDate: nil,
                                    title: "Instalment", projectName: estimate.title, sender: nil, recipient: nil,
                                    servicePeriod: "", paymentTerms: "", net: 290, vatRate: 0, vat: 0,
                                    milestoneID: milestoneID, billingSchedule: billing, billingBasis: 500,
                                    reimbursedCosts: items)
forecast.issuedInvoices = [issuedMilestone]
let forecast2030 = earnings(forecast, year: 2030)
check(forecast2030.actual[11] == 290 && forecast2030.expected[10] == 0,
      "Issued instalment appears at its actual date and is removed from its planned month")
check(earnings(forecast, year: 2031).expected[1] == 250, "Reimbursements do not reduce the remaining instalment")
let forecast2031 = earnings(forecast, year: 2031, today: reportDate(2031, 2))
check(forecast2031.actual[0] == 0 && forecast2031.actual[2] == nil && forecast2031.median == 0,
      "Completed months without invoices count toward the median and future months have no actuals")

var sent = ledger
sent.issuedInvoices?[0].sentOn = date
check(!sent.canUndoIssue(sent.issuedInvoices![0]), "Sent invoice retains its ledger entry")
try ledger.undoIssue(invoice.id)
check(ledger.voidedInvoices?.first?.invoice.number == invoice.number && ledger.invoiceNetTotal == 0 && ledger.openReimbursements == items, "Undo retains audit record and releases cost positions")
_ = try db.save(Project(id: posted.id, estimate: ledger))
check(try db.reservedInvoiceNumbers().contains(invoice.number), "Undone number remains reserved")
let corrected = IssuedInvoice(number: "TEST-002", issueDate: date, dueDate: nil, title: "Test correction",
                              projectName: estimate.title, sender: party, recipient: party, servicePeriod: "Sample month",
                              paymentTerms: "", net: -290, vatRate: 19, vat: -55.10, milestoneID: milestoneID,
                              correctionOf: invoice.id, correctionReason: "Test reversal", buyerReference: "TEST-ROUTE",
                              purchaseOrder: invoice.purchaseOrder, reimbursedCosts: items.map(\.reversed))
try sent.validateInvoice(corrected)
sent.issuedInvoices?.append(corrected)
check(sent.openReimbursements == items && sent.effectiveInvoicedTotal(for: milestoneID) == 0, "Reversal reopens reimbursable costs and milestone")
for entry in [invoice, corrected] {
    let structured = XRechnung(invoice: entry, precedingNumber: entry.correctionOf == nil ? nil : invoice.number)
    let bytes = try structured.xml()
    let xml = try XMLDocument(data: bytes)
    let lines = try xml.nodes(forXPath: "//*[local-name()='InvoiceLine' or local-name()='CreditNoteLine']")
    check(lines.count == 2, "UBL contains service and cost as individual positions")
    check(try xml.nodes(forXPath: "//*[local-name()='OrderReference']/*[local-name()='ID']").first?.stringValue == estimate.purchaseOrder, "UBL order reference")
    if XRechnungValidator.installed.available {
        _ = try XRechnungValidator.installed.validate(bytes)
        print("KoSIT accepted " + entry.number)
    }
}
var document = ClientDocument(german: false, invoice: true)
document.purchaseOrder = invoice.purchaseOrder
document.reimbursedCosts = items
let invoiceFees = invoice.positions.map { PhaseFee(name: $0.name, amount: $0.amount, items: []) }
let layout = document.contents(project: estimate.title, recipient: nil, fees: invoiceFees)
let pdf = try layout.pdfData()
let text = PDFDocument(data: pdf)?.string ?? ""
check(text.contains(reimbursed.title) && text.contains("PO<&-123") && !text.contains(plan.title), "PDF shows PO and charge with no private costs")
let template = WordTemplate(document: document)
for legacy in [false, true] {
    var oldTemplate = LetterLayout(invoice: true, footer: [])
    oldTemplate.add("{{project}}")
    oldTemplate.add("{{net}}")
    let file = directory.appendingPathComponent("sample.docx")
    try (legacy ? oldTemplate.wordData() : template.starter()).write(to: file)
    let result = try template.render(source: file, project: estimate.title, client: nil, fees: invoiceFees)
    try result.write(to: file)
    let pipe = Pipe(), unzip = Process()
    unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    unzip.arguments = ["-p", file.path, "word/document.xml"]
    unzip.standardOutput = pipe
    try unzip.run()
    let xml = try XMLDocument(data: pipe.fileHandleForReading.readDataToEndOfFile())
    unzip.waitUntilExit()
    let content = try xml.nodes(forXPath: "//*[local-name()='t']").compactMap(\.stringValue).joined(separator: " ")
    check(content.contains(reimbursed.title) && content.contains("PO<&-123"), "Custom DOCX includes PO and reimbursement with pre-existing and current templates")
}
let draft = ExportedDocument(filename: "draft_v09.docx", data: Data(), date: date, proposal: false, net: invoice.net, phaseFees: [], exportVersion: 9)
ledger.documents = [draft]
ledger.discardDraft(draft.id)
check(ledger.documents?.isEmpty == true && ledger.discardedExportVersions?["invoice"] == 9, "Draft discard preserves numbering")
print("Financial, invoice export and undo checks passed.")
