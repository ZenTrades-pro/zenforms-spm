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
