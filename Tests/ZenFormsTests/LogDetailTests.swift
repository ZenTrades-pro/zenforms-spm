import Foundation
import Testing
@testable import ZenForms

/// ZD-6272: form downloads are logged as a summary unless the host app turns full detail on.
@Suite(.serialized) struct LogDetailTests {

    @Test func detailIsOffByDefaultAndExpires() {
        ZenForms.setLogDetail(readLogsUntil: nil, downloadBodiesUntil: nil)
        #expect(!FPLogDetail.isReadLoggingOn && !FPLogDetail.isDownloadBodyLoggingOn)
        ZenForms.setLogDetail(readLogsUntil: .distantFuture, downloadBodiesUntil: Date().addingTimeInterval(-1))
        #expect(FPLogDetail.isReadLoggingOn && !FPLogDetail.isDownloadBodyLoggingOn)
        ZenForms.setLogDetail(readLogsUntil: nil, downloadBodiesUntil: nil)
    }

    @Test func downloadsAreSummarizedAndSavesAreNot() {
        ZenForms.setLogDetail(readLogsUntil: nil, downloadBodiesUntil: nil)
        let downloads: [FPFormsApiName] = [.getPreviousFPForms([:]), .getCustomFormsForTicket([:]), .getFPFormDetails([:]), .getCommonTemplates([:])]
        let saves: [FPFormsApiName] = [.addCustomForm([:]), .updateCustomForm([:]), .updateCustomFormSection([:]), .deleteCustomForms([:])]
        for route in downloads { #expect(route.fpLoggerModal?.summarizesSuccessBody == true) }
        for route in saves { #expect(route.fpLoggerModal?.summarizesSuccessBody == false) }

        ZenForms.setLogDetail(readLogsUntil: nil, downloadBodiesUntil: .distantFuture)
        for route in downloads { #expect(route.fpLoggerModal?.summarizesSuccessBody == false) }
        #expect(FPFormsApiName.getFPFormTemplates.fpLoggerModal?.summarizesSuccessBody == true)
        ZenForms.setLogDetail(readLogsUntil: nil, downloadBodiesUntil: nil)
    }

    @Test func summaryHidesSecretsIncludingOnesCutOff() {
        func prefix(_ text: String, _ max: Int) -> String { FPLogSecretMasker.maskedPrefix(of: Data(text.utf8), maxBytes: max) }
        #expect(prefix(#"{"accessToken":"SECRET","id":1}"#, 1_000) == #"{"accessToken":"Removed for security","id":1}"#)
        #expect(!prefix(#"{"refreshToken":"SECRETSECRET"}"#, 22).contains("SEC"))
    }

    @Test func tokensInServerRepliesAreHidden() {
        #expect(FPLogSecretMasker.mask(#"{"requestId":"SECRET","status":"success"}"#) == #"{"requestId":"Removed for security","status":"success"}"#)
        #expect(!FPLogSecretMasker.mask(#"{"access-token":"SECRET","refresh-token":"SECRET"}"#).contains("SECRET"))
        let logged = FPLogSecretMasker.mask([["responseBody": ["requestId": "SECRET", "result": ["name": "Tom"]]]].getDatadogJson())
        #expect(!logged.contains("SECRET") && logged.contains("Tom"))
        let reply = Data(#"{"status":"success","requestId":"SECRETSECRET","result":[]}"#.utf8)
        for max in [40, 1_000] {
            #expect(!FPLogSecretMasker.maskedPrefix(of: reply, maxBytes: max).contains("SECRET"))
        }
        let plain = #"{"requestId":null,"result":{"ticketId":5}}"#
        #expect(FPLogSecretMasker.mask(plain) == plain)
    }
}

/// ZD-6272: saving blank form templates sends one summary log; everything else is logged in full.
@Suite(.serialized) struct TemplateSaveLogTests {

    private final class LogRecorder: ZenFormsLogDelegate {
        private let lock = NSLock()
        private var logs: [(message: String, isError: Bool)] = []
        private func add(_ log: [String: Any], isError: Bool) {
            lock.lock(); defer { lock.unlock() }
            logs.append((log["message"] as? String ?? "", isError))
        }
        func sendDebugLog(_ dictLog: [String: Any]) { add(dictLog, isError: false) }
        func sendErrorLog(_ dictLog: [String: Any]) { add(dictLog, isError: true) }
        func messages(containing text: String, isError: Bool = false) -> [String] {
            lock.lock(); defer { lock.unlock() }
            return logs.filter { $0.isError == isError && $0.message.contains(text) }.map(\.message)
        }
    }

    @Test func onlyBlankTemplateWritesAreSummarized() {
        let insert = "INSERT INTO T (id) VALUES (1)"
        #expect(FPTemplateSaveLogScope.covers(FPFieldDetailsTemplateDatabaseManager(isBlankTemplate: true), insert))
        #expect(FPTemplateSaveLogScope.covers(FPSectionDetailsTemplateDatabaseManager(isBlankTemplate: true), insert))
        #expect(!FPTemplateSaveLogScope.covers(FPFieldDetailsTemplateDatabaseManager(isBlankTemplate: true), "Query: SELECT 1 Results: 1 rows"))
        #expect(!FPTemplateSaveLogScope.covers(FPFieldDetailsTemplateDatabaseManager(), insert))
        #expect(!FPTemplateSaveLogScope.covers(FPSectionDetailsTemplateDatabaseManager(), insert))
        #expect(!FPTemplateSaveLogScope.covers(FPFieldDetailsDatabaseManager(), insert))
        #expect(!FPTemplateSaveLogScope.covers(FPSectionDetailsDatabaseManager(), insert))
        #expect(!FPTemplateSaveLogScope.covers(FPFormsDatabaseManager(), insert))
        #expect(!FPTemplateSaveLogScope.covers(FPTableDraftDatabaseManager(), insert))
    }

    /// A form without a ticket is saved with ticket 0, into the template tables. What was typed must still be logged.
    @Test func formWithoutTicketIsLoggedInFullAndBlankTemplateIsNot() async throws {
        let recorder = LogRecorder()
        let previous = ZenForms.shared.logDelegate
        ZenForms.shared.logDelegate = recorder
        defer { ZenForms.shared.logDelegate = previous }
        FPLocalDatabaseManager.shared.migrateGRDB()

        func save(_ id: String, moduleId: Int) async -> [Bool] {
            func form(_ value: String) -> FPForms {
                let field = FPFieldDetails()
                field.objectStringId = "\(id)-field"; field.sectionStringId = "\(id)-section"; field.value = value
                let section = FPSectionDetails()
                section.objectStringId = "\(id)-section"; section.fields = [field]
                let form = FPForms()
                form.objectId = id; form.objectStringId = id; form.sections = [section]
                return form
            }
            let manager = FPFormsDatabaseManager()
            let inserted = await withCheckedContinuation { done in
                manager.insertForm(form: form("\(id)-first"), ticketId: 0, moduleId: moduleId) { done.resume(returning: $1) }
            }
            let updated = await withCheckedContinuation { done in
                manager.updateForm(form: form("\(id)-second"), ticketId: 0, moduleId: moduleId, shouldUpdateBySqliteId: false) { done.resume(returning: $1) }
            }
            return [inserted, updated]
        }
        let run = UUID().uuidString
        #expect(await save("filled-\(run)", moduleId: FPFormMduleId) == [true, true])
        #expect(await save("blank-\(run)", moduleId: FPFormTemplateModuleId) == [true, true])

        #expect(recorder.messages(containing: "filled-\(run)-first").count == 1)
        #expect(recorder.messages(containing: "filled-\(run)-second").count == 1)
        #expect(recorder.messages(containing: "blank-\(run)-first").isEmpty)
        #expect(recorder.messages(containing: "blank-\(run)-second").isEmpty)
        try await Task.sleep(for: .seconds(FPTemplateSaveLogScope.idleSeconds + 1))
        #expect(recorder.messages(containing: "Form template save summary (4 statements)").count == 1)
    }

    @Test func countsStatementsByTypeAndTable() {
        let summary = FPStatementLogSummary(title: "Save", loggerName: "")
        for _ in 0..<3 { summary.record("INSERT INTO FPFieldDetailsTemplate (id,name) VALUES ('1','Tom')") }
        summary.record("DELETE FROM FPSectionDetailsTemplate\n WHERE id = '1'")
        #expect(summary.takeMessage() == "Save (4 statements): DELETE FPSectionDetailsTemplate x1, INSERT FPFieldDetailsTemplate x3")
        #expect(summary.takeMessage() == nil)
    }

    @Test func templateSavesSendOneSummaryAndOtherLogsStayInFull() async throws {
        let recorder = LogRecorder()
        let previous = ZenForms.shared.logDelegate
        ZenForms.shared.logDelegate = recorder
        defer { ZenForms.shared.logDelegate = previous }

        let db = FPLocalDatabaseManager.shared
        let template = FPFieldDetailsTemplateDatabaseManager(isBlankTemplate: true)
        for i in 0..<500 { db.printAndSendLogToDatadog(template, queryString: "INSERT INTO FPFieldDetailsTemplate (id) VALUES ('zd6272-\(i)')") }
        db.printAndSendLogToDatadog(template, queryString: "DB Error: zd6272", isError: true)
        db.printAndSendLogToDatadog(FPFieldDetailsDatabaseManager(), queryString: "INSERT INTO FieldDetails (value) VALUES ('zd6272-typed')")

        #expect(recorder.messages(containing: "DB Error: zd6272", isError: true).count == 1)
        #expect(recorder.messages(containing: "zd6272-typed").count == 1)
        #expect(recorder.messages(containing: "Form template save summary").isEmpty)

        try await Task.sleep(for: .seconds(FPTemplateSaveLogScope.idleSeconds + 1))
        let summaries = recorder.messages(containing: "Form template save summary")
        #expect(summaries.count == 1)
        #expect(summaries.first?.contains("INSERT FPFieldDetailsTemplate x500") == true)
        #expect(recorder.messages(containing: "VALUES ('zd6272-").count == 1)
    }
}
