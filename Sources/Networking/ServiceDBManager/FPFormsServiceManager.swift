//
//  FPFormsServiceManager.swift
//  crm
//
//  Created by SmartServ-Shristi on 6/29/20.
//  Copyright © 2020 SmartServ. All rights reserved.
//

import Foundation
import UIKit
internal import SSMediaManager

let FPFormMduleId = 33
let FPFormTemplateModuleId = 32

let commonFPFormTemplates = "fpFormTemplate"

extension Notification.Name {
    static let fpAttachmentUploadDidStart = Notification.Name("fpAttachmentUploadDidStart")
    static let fpAttachmentUploadDidFinish = Notification.Name("fpAttachmentUploadDidFinish")
}

private enum FPUploadStatusNotificationKey {
    static let fileName = "fileName"
}

class FPFormsServiceManager: NSObject {
    typealias completionHandler = () -> ()
    typealias successCompletionHandler = (_ success: Bool) -> ()
    typealias GetFormWithError = (_ form: FPForms?, _ _error: Error?) -> ()
    typealias GetFormsWithError = (_ forms: [FPForms], _ _error: Error?) -> ()
    typealias errorCompletionHandler = (Error?) -> ()
    typealias GetCheckListWithError = (_ checkList: [String:Any], _ _error: Error?) -> ()
    typealias GetRecomendationListWithError = (_ recomendation: [String], _ _error: Error?) -> ()
    typealias GetInspectionFormsCompletionBlock = (_ forms: [FPForms], _ total:Int, _ error: Error?) -> Void
    
    /// Serial queue used only by the common/fp/form/bulk save. Tagged so database logging can recognise
    /// statements executed on it and summarise them (see FPBulkSaveLogScope).
    static let serialQueueBulkInspectionFormsSave: DispatchQueue = {
        let queue = DispatchQueue(label: "com.queue.serialQueueBulkInspectionFormsSave")
        queue.setSpecific(key: FPBulkSaveLogScope.key, value: true)
        return queue
    }()

    /// Serial queue used only to save downloaded form templates (common/fp/formtemplatecf/list).
    /// Tagged like the bulk-save queue so its SQL statements are logged as one summary.
    static let serialQueueFormTemplatesSave: DispatchQueue = {
        let queue = DispatchQueue(label: "com.queue.serialQueueFormTemplatesSave")
        queue.setSpecific(key: FPBulkSaveLogScope.key, value: true)
        return queue
    }()

    private static let fpformQueue = DispatchQueue(label: "com.fp.form.sync", qos: .userInitiated)
    
    static let router = FPRouter<FPFormsApiName>()
    
    private static let computedFieldsTTL: TimeInterval = 300 // 5 minutes

    /// Call after a successful form/section save to force a fresh fetch next time the form opens.
    static func invalidateComputedFieldsCache(ticketID: String) {
        UserDefaults.standard.removeObject(forKey: "computedFields_fetchedAt_\(ticketID)")
    }

    class func getComputedFields(ticketID: String) {
        guard FPUtility.isConnectedToNetwork() else { return }

        // Skip API call if cached data exists and is fresh (within TTL)
        let tsKey = "computedFields_fetchedAt_\(ticketID)"
        if let lastFetch = UserDefaults.standard.object(forKey: tsKey) as? Date,
           Date().timeIntervalSince(lastFetch) < computedFieldsTTL,
           let existing = UserDefaults.computedFields?[ticketID] as? [String: Any], !existing.isEmpty {
            return
        }

        var parms: [String: Any] = ["ticketId": ticketID]
        router.request(.getComputedFields(parms)) { json, data, response, error in
            if let tokens = (json?["result"] as? [String: Any])?["tokens"] as? [String: Any] {
                var fields = UserDefaults.computedFields ?? [:]
                fields[ticketID] = tokens
                UserDefaults.computedFields = fields
                UserDefaults.standard.set(Date(), forKey: tsKey)
            }
        }
    }
    
    class func getZenFormConstants(){
        guard FPUtility.isConnectedToNetwork() else {
            return
        }
        guard let userId  = UserDefaults.standard.string(forKey: "userId"), !userId.isEmpty, userId != "0" else { return  }
        let parms:[String:Any] = [:]
        router.request(.getFPFormConstants(parms)) { json, data, response, error in
            if let result = json?["result"] as? [String:Any]{
                UserDefaults.dictConstants = result
            }
        }
    }
    
    class func preComileFPForm(form:FPForms, ticketID:String, completion: completionHandler? = nil) {
        guard FPUtility.isConnectedToNetwork(), let formId = form.objectId else {
            completion?()
            return
        }
        var parms:[String:Any] = [:]
        parms["ticketId"] = ticketID
        router.request(.preCompileFPForm(formId, params: parms)) { (json, _data, response, _error) in
            if let error = _error {
                debugPrint(error.localizedDescription)
            }
            completion?()
        }
    }
    
    class func addSignaturesToFPForm(showLoader: Bool, form:FPForms, ticketID:NSNumber, params : [String: Any], completion: @escaping errorCompletionHandler) {
        
        if showLoader {
            DispatchQueue.main.async {
                FPUtility.showHUDWithLoadingMessage()
            }
        }
        
        guard FPUtility.isConnectedToNetwork(), let formId = form.objectId else {
            if showLoader {
                FPUtility.hideHUD()
            }
            completion(nil)
            return
        }
        router.request(.addSignaturesToFPForm(formId, params: params)) { (json, _data, response, error) in
            if showLoader {
                FPUtility.hideHUD()
            }
            if error == nil{
                guard let result = json?["result"] as? [String: Any] else {
                    let tempError = FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("lbl_Something_went_wrong"))
                    FPUtility.printErrorAndShowAlert(error: tempError)
                    completion(error)
                    return
                }
                completion(nil)
            } else {
                FPUtility.printErrorAndShowAlert(error: error)
                completion(error)
            }
        }
    }
    
    
    class func upsertLocalData(ticketId: NSNumber, moduleId: Int, form: FPForms, completion: @escaping GetFormWithError) {
        FPFormsDatabaseManager().upsert(form: form, ticketId: ticketId, moduleId: moduleId) { nform, success in
            if success {
                completion(nform, nil)
            }else {
                let tempError = FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("lbl_Something_went_wrong"))
                completion(nil, tempError)
            }
        }
    }
    
    
    class func upsertServerData(ticketId: NSNumber, moduleId: Int, localForm: FPForms, serverform:FPForms, completion: @escaping GetFormWithError) {
        FPFormsDatabaseManager().updateServerFormOnly(form: serverform, ticketId: ticketId) { form, success in
            let serverSections = serverform.sections ?? []
            let localSqliteId = localForm.sqliteId ?? 0
            let group = DispatchGroup()
            serverSections.forEach { section in
                section.moduleEntityLocalId = localSqliteId
                if let localSection = localForm.sections?.filter({$0.sortPosition == section.sortPosition}).first {
                    section.sqliteId = localSection.sqliteId
                    FPSectionDetailsDatabaseManager().deleteSectionDetails(forArray: [localSection])
                    group.enter()
                    FPSectionDetailsDatabaseManager().insertSectionDetails([section], localSqliteId) { _ in
                        group.leave()
                    }
                }
            }
            // Wait for all section writes to commit before fetching — prevents the list
            // pre-fetch in formUpdated(completion:) from reading stale section data.
            group.notify(queue: .global(qos: .userInitiated)) {
                FPFormsDatabaseManager().fetchFormBy(sqliteId: localSqliteId, shouldIncludeMedia: false, moduleId: FPFormMduleId) { form in
                    completion(form, nil)
                }
            }
        }
    }
    
    /**
     This function is used to update partial section of form only
     */
    
    class func upsertDataForPartialSave(ticketId: NSNumber, moduleId: Int, section: FPSectionDetails, completion: @escaping GetFormWithError) {
        FPFormsDatabaseManager().upsertForPartialSave(section: section, ticketId: ticketId, moduleId: moduleId) { success in
            if success {
                completion(FPForms(), nil)
            }else {
                let tempError = FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("lbl_Something_went_wrong"))
                completion(nil, tempError)
            }
        }
        
    }
    
    class func markFormUnsync(form: FPForms, ticketId: NSNumber, moduleId: Int , completion: @escaping ((Bool) -> ())) {
        
        FPFormsDatabaseManager().markPartialFormNeedtoSync(form: form, ticketId: ticketId, moduleId: moduleId, shouldUpdateBySqliteId: true) { success in
            completion(success)
        }
    }
    
    class func markFormLocallySync(form: FPForms, ticketId: NSNumber, completion: @escaping ((Bool) -> ())) {
        FPFormsDatabaseManager().markFormLocallySync(form: form, ticketId: ticketId, completion: completion)
    }
    
    class func deleteFormLocally(form: FPForms, ticketId:NSNumber, moduleId: Int, completion: @escaping GetFormWithError) {
        DispatchQueue.global(qos: .userInitiated).async {
            FPFormsDatabaseManager().deleteFormBySqliteId(form: form, moduleId: moduleId, ticketId: ticketId) { success in
                if success {
                    let fid = form.sqliteId?.stringValue ?? form.localClientId ?? "0"
                    FPTableDraftDatabaseManager().deleteAllDraftsForForm(ticketId: ticketId.stringValue, formLocalId: fid)
                    completion(form, nil)
                }else {
                    let tempError = FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("lbl_Something_went_wrong"))
                    completion(form, tempError)
                }
            }
        }
    }
    
    class func fetchFormBy(objectId:String, completion:@escaping (_ form: FPForms?) -> ()) {
        FPFormsDatabaseManager().fetchFormBy(objectId: objectId, moduleId: FPFormMduleId, shouldIncludeMedia: true) { form in
            completion(form)
        }
    }
    
    class func getCustomFPForms(ticketId:NSNumber, serviceAddressId:NSNumber, sectionDelta:Bool = false, shouldFetchOnline:Bool, showLoader: Bool, completion: @escaping (_ forms: [FPForms]) -> Void) {
        if showLoader {
            DispatchQueue.main.async {
                FPUtility.showHUDWithLoadingMessage()
            }
        }
        if shouldFetchOnline {
            self.fetchCustomFormsForTicket(ticketId: ticketId, serviceAddressId: serviceAddressId, sectionDelta: sectionDelta, showLoader: showLoader) { (result) in
                if showLoader {
                    FPUtility.hideHUD()
                }
                completion(result)
            }
        }else {
            FPFormsDatabaseManager().fetchFormsFromLocal(ticketId: ticketId, moduleId: FPFormMduleId) { fpForms in
                if showLoader {
                    FPUtility.hideHUD()
                }
                completion(fpForms ?? [])
            }
        }
    }
    
    
    class func fetchCustomFormsForTicket(ticketId:NSNumber, serviceAddressId:NSNumber, sectionDelta:Bool, showLoader: Bool, completion: @escaping (_ forms: [FPForms]) -> Void) {
        if showLoader {
            DispatchQueue.main.async {
                FPUtility.showHUDWithLoadingMessage()
            }
        }
        guard FPUtility.isConnectedToNetwork() else {
            if showLoader {
                FPUtility.hideHUD()
            }
            completion([FPForms]())
            return
        }
        
        var params = [String: Any]()
        params["ticketId"] = ticketId
        if sectionDelta{
            params["sectionDelta"] = sectionDelta
        }
        router.request(.getCustomFormsForTicket(params)) { (json, _data, response, _error) in
            DispatchQueue.global(qos: .background).async {
                var fpFormsArray = [FPForms]()
                if _error == nil {
                    guard let results = json?["result"] as? [[String: Any]] else {
                        return
                    }
                    let group = DispatchGroup()
                    var tmpArr = [String]()
                    tmpArr = UserDefaults.standard.object(forKey: "arrDownloadingInspectionForms") as? [String] ?? []
                    for dict in results {
                        group.enter()
                        if let currentStatus = dict["downloadStatus"] as? String, currentStatus == "IN_PROGRESS", let formId = dict["id"] as? String, !formId.isEmpty, !tmpArr.contains(formId){
                            tmpArr.append(formId)
                        }
                        let fpForm = FPForms(dict: dict, isForLocal: true)
                        fpFormsArray.append(fpForm)
                        if sectionDelta{
                            FPFormsDatabaseManager().updateForm(form: fpForm, ticketId: ticketId, moduleId: FPFormMduleId, shouldUpdateBySqliteId: false, sectionDelta: sectionDelta) { _ , success in
                                group.leave()
                            }
                        }else{
                            group.leave()
                        }
                    }
                    group.notify(queue: .main) {
                        if showLoader {
                            FPUtility.hideHUD()
                        }
                        UserDefaults.standard.set(tmpArr,forKey: "arrDownloadingInspectionForms")
                        completion(fpFormsArray)
                    }
                } else {
                    if showLoader {
                        FPUtility.hideHUD()
                    }
                    completion(fpFormsArray)
                }
            }
        }
    }
    
    
    class func getFilesFromForm(form: FPForms){
        // Reset data holder to clear any previous form's attachments before loading new form
        FPFormDataHolder.shared.resetData()
        // Set the session ID to this form's sqliteId to properly associate attachments with this form
        FPFormDataHolder.shared.currentFormSessionId = form.sqliteId?.stringValue ?? UUID().uuidString
        FPFormDataHolder.shared.customForm = form
        FPFormDataHolder.shared.getFilesFromValue(form: form)
        
    }
    
    class func getProceessedForm(isNew:Bool)->FPForms{
        return FPFormDataHolder.shared.getProcessedForm(isNew:isNew)!
    }
    
    
    class func uploadMediasAttached(completion: @escaping (_ status: Bool) -> Void) {
        guard FPUtility.isConnectedToNetwork() else {
            FPFormDataHolder.shared.saveFilesForOfflineSupport()
            completion(true)
            return
        }
        let allFiles = FPFormDataHolder.shared.getFiledFilesArray()
        var pendingUploads: [(indexPath: IndexPath, mediaIndex: Int, media: SSMedia)] = []
        for (indexPath, medias) in allFiles {
            for (idx, media) in medias.enumerated() {
                if fpIsPendingUpload(media) {
                    pendingUploads.append((indexPath: indexPath, mediaIndex: idx, media: media))
                }
            }
        }
        compressAndUploadMedia(pendingUploads: pendingUploads, completion: completion)
    }

    class func uploadMediasAttachedForCurrentSection(section: Int, completion: @escaping (_ status: Bool) -> Void) {
        let allFiles = FPFormDataHolder.shared.getFiledFilesArrayForSection(section: section)
        guard FPUtility.isConnectedToNetwork() else {
            FPFormDataHolder.shared.saveFilesForOfflineSupportPartialSection(sectionfiledFiles: allFiles)
            completion(true)
            return
        }
        var pendingUploads: [(indexPath: IndexPath, mediaIndex: Int, media: SSMedia)] = []
        for (indexPath, medias) in allFiles {
            for (idx, media) in medias.enumerated() {
                if fpIsPendingUpload(media) {
                    pendingUploads.append((indexPath: indexPath, mediaIndex: idx, media: media))
                }
            }
        }
        compressAndUploadMedia(pendingUploads: pendingUploads, completion: completion)
    }

    // Two-phase upload to balance memory safety and performance:
    // Phase 1 — compress sequentially: only one full-res UIImage (~47 MB) in memory at a time,
    //           preventing the OOM crashes seen with the original concurrent approach.
    // Phase 2 — upload with a sliding window: Alamofire streams from the file URL so no UIImage
    //           is held in memory. At most maxConcurrentUploads uploads run at a time — prevents
    //           URLSession thread explosion and backend saturation for large batches (50-500 images).
    //           Each completion kicks off the next pending item (all on main queue, no locks needed).
    private static let maxConcurrentUploads = 4

    private static func uploadDisplayName(for media: SSMedia) -> String {
        let normalized = media.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalized.isEmpty {
            return normalized
        }
        if let filePath = media.filePath, !filePath.isEmpty {
            return URL(fileURLWithPath: filePath).lastPathComponent
        }
        return FPLocalizationHelper.localize("lbl_attachment")
    }
    
    /// Pending = a real, non-empty local path and no uploaded URL yet.
    private static func fpIsPendingUpload(_ media: SSMedia) -> Bool {
        guard let path = media.filePath, !path.isEmpty else { return false }
        return (media.serverUrl ?? "").isEmpty
    }

    /// A file is only safe to upload if it exists and is not empty.
    private static func fpIsUsableMediaFile(_ path: String?) -> Bool {
        guard let path = path, !path.isEmpty,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? NSNumber else { return false }
        return size.int64Value > 0
    }

    static func resolveUploadSource(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        if fpIsUsableMediaFile(path) { return path }

        // Older drafts can retain an absolute path from a previous app data container.
        let savedURL = URL(fileURLWithPath: path)
        let savedDirectory = savedURL.deletingLastPathComponent()
        guard savedDirectory.lastPathComponent == "Documents",
              UUID(uuidString: savedDirectory.deletingLastPathComponent().lastPathComponent) != nil,
              let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }

        let currentPath = documents.appendingPathComponent(savedURL.lastPathComponent).path
        return fpIsUsableMediaFile(currentPath) ? currentPath : nil
    }

    private static func prepareMediaForUpload(
        _ media: SSMedia,
        context: String,
        completion: @escaping (SSMedia?) -> Void
    ) {
        func fail(_ description: String, code: Int) {
            let error = NSError(
                domain: "ZenForms.MediaUpload", code: code,
                userInfo: [NSLocalizedDescriptionKey: description]
            )
            // Which file, where it was expected, its size (-1 = missing, 0 = empty) and which form.
            let path = media.filePath ?? ""
            let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? -1
            let form = FPFormDataHolder.shared.customForm
            FPUtility.logMediaWriteFailure(error, context: context, attributes: [
                "attachment.path": (path as NSString).pathComponents.suffix(2).joined(separator: "/"),
                "attachment.fileSize": size,
                "form.id": form?.objectId ?? "",
                "form.ticketId": form?.ticketId?.intValue ?? 0
            ])
            completion(nil)
        }

        guard let sourcePath = resolveUploadSource(media.filePath) else {
            // Keep completion asynchronous for batches of missing attachments.
            DispatchQueue.main.async {
                fail("Local attachment file is missing, empty, or not a regular file before compression",
                     code: 1)
            }
            return
        }

        ZenForms.shared.failedFilesTrackingDelegate?.trackDeferredAttachmentCleanup(filePath: sourcePath)
        var localMedia = media
        localMedia.filePath = sourcePath
        SSMediaManager.shared.compressMediaFile(media: localMedia) { compressedMedia, success in
            let outputPath = compressedMedia.filePath ?? sourcePath
            guard success else {
                fail("Media compressor reported failure", code: 2)
                return
            }
            guard fpIsUsableMediaFile(outputPath) else {
                fail("Media compressor returned an unusable output file", code: 3)
                return
            }

            var preparedMedia = compressedMedia
            preparedMedia.filePath = outputPath
            completion(preparedMedia)
        }
    }

    private static let fpUploadFailedAlertFileNameLimit = 3

    private static func fpShowUploadFailedAlert(count: Int, fileNames: [String] = []) {
        DispatchQueue.main.async {
            let key = "msg_attachment_upload_failed"
            var text = FPLocalizationHelper.localize(key)
            if text == key {
                text = "Some attachments could not be uploaded. Check your connection and try again, or remove the attachment."
            }

            let visibleFileNames = Array(fileNames
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .prefix(fpUploadFailedAlertFileNameLimit))
            let remainingCount = max(0, count - visibleFileNames.count)

            var fileLines = visibleFileNames
            if !fileLines.isEmpty, remainingCount > 0 { fileLines.append("+\(remainingCount) more") }

            let plainMessage = fileLines.isEmpty
                ? "\(text) (\(count))"
                : text + "\n\n" + fileLines.joined(separator: "\n")

            let alert = FPUtility.showAlertController(
                title: FPLocalizationHelper.localize("error_dialog_title"),
                message: plainMessage,
                completion: nil)

            // Full file names, one per line, a little smaller than the intro so a long name does not wrap.
            guard !fileLines.isEmpty else { return }
            let attributed = NSMutableAttributedString(
                string: text + "\n\n",
                attributes: [.font: UIFont.preferredFont(forTextStyle: .subheadline), .foregroundColor: UIColor.label])
            attributed.append(NSAttributedString(
                string: fileLines.joined(separator: "\n"),
                attributes: [.font: UIFont.systemFont(ofSize: 12), .foregroundColor: UIColor.secondaryLabel]))
            alert.setValue(attributed, forKey: "attributedMessage")
        }
    }

    private static func postUploadStatusNotification(name: Notification.Name, media: SSMedia) {
        let fileName = uploadDisplayName(for: media).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fileName.isEmpty else { return }

        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: name,
                object: nil,
                userInfo: [FPUploadStatusNotificationKey.fileName: fileName]
            )
        }
    }

    private static func uploadSessionCheck() -> () -> Bool {
        let session = FPFormDataHolder.shared.currentFormSessionId
        let generation = FPFormDataHolder.shared.attachmentUploadGeneration
        return {
            FPFormDataHolder.shared.currentFormSessionId == session &&
                FPFormDataHolder.shared.attachmentUploadGeneration == generation
        }
    }

    private static func compressAndUploadMedia(
        pendingUploads: [(indexPath: IndexPath, mediaIndex: Int, media: SSMedia)],
        completion: @escaping (_ status: Bool) -> Void
    ) {
        guard !pendingUploads.isEmpty else {
            DispatchQueue.main.async { completion(true) }
            return
        }
        let isCurrentSession = uploadSessionCheck()
        compressMediasSequentially(pendingUploads: pendingUploads, isCurrentSession: isCurrentSession) { compressedUploads, compressionFailedFileNames in
            let group = DispatchGroup()
            var nextIndex = 0
            // Files dropped before upload (compression failed / empty file) count as failures.
            var failedCount = pendingUploads.count - compressedUploads.count
            var failedFileNames = compressionFailedFileNames

            // startNext() and all mutations of nextIndex/failedCount run on main queue — no locks needed.
            func startNext() {
                guard isCurrentSession(), nextIndex < compressedUploads.count else { return }
                let item = compressedUploads[nextIndex]
                nextIndex += 1
                group.enter()
                postUploadStatusNotification(name: .fpAttachmentUploadDidStart, media: item.media)
                SSMediaManager.shared.uploadCompressedFile(
                    media: item.media,
                    baseS3URL: s3EnvironmentString,
                    indexPath: item.indexPath,
                    index: item.mediaIndex
                ) { json, _, _, error, _, _ in
                    DispatchQueue.main.async {
                        defer {
                            startNext()
                            group.leave()
                        }
                        guard isCurrentSession() else { return }
                        if error == nil, let s3URL = json?["s3URL"] as? String, !s3URL.isEmpty,
                           FPFormDataHolder.shared.getFiledFilesArray()[item.indexPath]?[safe: item.mediaIndex] == item.original {
                            FPFormDataHolder.shared.updateServerUrl(
                                url: s3URL,
                                key: item.indexPath,
                                index: item.mediaIndex,
                                preparedMedia: item.media
                            )
                        } else {
                            failedCount += 1
                            failedFileNames.append(uploadDisplayName(for: item.media))
                        }
                        postUploadStatusNotification(name: .fpAttachmentUploadDidFinish, media: item.media)
                    }
                }
            }

            for _ in 0..<min(maxConcurrentUploads, compressedUploads.count) { startNext() }
            group.notify(queue: .main) {
                guard isCurrentSession() else { completion(false); return }
                if failedCount > 0 { fpShowUploadFailedAlert(count: failedCount, fileNames: failedFileNames) }
                completion(failedCount == 0)
            }
        }
    }

    private static func compressMediasSequentially(
        pendingUploads: [(indexPath: IndexPath, mediaIndex: Int, media: SSMedia)],
        isCurrentSession: @escaping () -> Bool,
        completion: @escaping ([(indexPath: IndexPath, mediaIndex: Int, media: SSMedia, original: SSMedia)], [String]) -> Void
    ) {
        guard !pendingUploads.isEmpty else { completion([], []); return }

        // Single pre-allocated array — append is O(1) amortised vs O(N) per step with `result + [item]`.
        var result: [(indexPath: IndexPath, mediaIndex: Int, media: SSMedia, original: SSMedia)] = []
        var failedFileNames: [String] = []
        result.reserveCapacity(pendingUploads.count)

        // compressNext and all result mutations run on main queue (compressMediaFile completion is main).
        func compressNext(index: Int) {
            guard isCurrentSession(), index < pendingUploads.count else { completion(result, failedFileNames); return }
            let item = pendingUploads[index]
            prepareMediaForUpload(item.media, context: "FPFormsServiceManager.compressMediasSequentially") { preparedMedia in
                if let preparedMedia {
                    result.append((indexPath: item.indexPath, mediaIndex: item.mediaIndex, media: preparedMedia, original: item.media))
                } else {
                    failedFileNames.append(uploadDisplayName(for: item.media))
                }
                compressNext(index: index + 1)
            }
        }

        compressNext(index: 0)
    }
    
    class func routeToOfflinePartialSaveCustomFormSection(ticketId: NSNumber, section: FPSectionDetails, form: FPForms, completion: @escaping GetFormWithError) {
        DispatchQueue.global(qos: .utility).async {
            form.isSyncedToServer = false
            section.isSyncedToServer = false
            self.markFormUnsync(form: form, ticketId: ticketId, moduleId: FPFormMduleId) { _ in
                let results = AssetFormLinkingDatabaseManager().fetchAssetLinkigDataFor(customForm: form)
                for linkdata in results{
                    let updated = linkdata
                    updated.isNotConfirmed = false
                    AssetFormLinkingDatabaseManager().upsert(item: updated){  _ in }
                }
                section.moduleEntityLocalId = form.sqliteId
                self.upsertDataForPartialSave(ticketId: ticketId, moduleId: FPFormMduleId, section: section) { form, error in
                    completion(form, error)
                }
            }
        }
    }
    
    /**
     This function is used to save partial function api where we pass forms id, template Id and section object
     */
    
    class func routeToPartialSaveCustomFormSection(ticketId: NSNumber, section: FPSectionDetails, justScannedSection:Bool = false, form: FPForms, sectionIndex: Int, setSynced: Bool, assetLinkDetail:[String:Any]? = nil, completion: @escaping GetFormWithError) {
        
        let assetdbMnger = AssetFormLinkingDatabaseManager()
        guard FPUtility.isConnectedToNetwork() else {
            fpformQueue.async {
                form.isSyncedToServer = false
                section.isSyncedToServer = false
                self.markFormUnsync(form: form, ticketId: ticketId, moduleId: FPFormMduleId) { _ in
                    if !justScannedSection{
                        let results = assetdbMnger.fetchAssetLinkigDataFor(customForm: form)
                        for linkdata in results {
                            linkdata.isNotConfirmed = false
                            assetdbMnger.upsert(item: linkdata) { _ in }
                        }
                    }
                    section.moduleEntityLocalId = form.sqliteId
                    self.upsertDataForPartialSave(ticketId: ticketId, moduleId: FPFormMduleId, section: section) { form, error in
                        DispatchQueue.main.async {
                            completion(form, error)
                        }
                    }
                }
            }
            return
      }

       var params = [String: Any]()
       if let objectId = form.objectId, let intvalue = Int(objectId) {
           params["moduleEntityId"] = intvalue
       }else{
           params["moduleEntityId"] = form.objectId
       }
       params["ticketId"] = ticketId
       params["sectionDetails"] = section.getJSON()
       
       if let data = assetLinkDetail, !data.isEmpty, !ZenForms.assetInspectionEnabled || form.formType == .individualAsset {
           params["assetLinkingDetails"] = data
       }
       if let deletedSections = FPFormDataHolder.shared.customForm?.deletedSections, !deletedSections.isEmpty{
           let arrSections = deletedSections.components(separatedBy: ",")
           let delSections = arrSections.compactMap({Int($0)})
           if !delSections.isEmpty{
               params["delete"] = ["section":delSections]
           }
       }
        router.request(.updateCustomFormSection(params)) { (json, _data, response, _error ) in
            fpformQueue.async {
                guard _error == nil else {
                    FPUtility.hideHUD()
                    self.saveSectionLocallyAfterFailedPush(ticketId: ticketId, section: section, form: form,
                                                           justScannedSection: justScannedSection,
                                                           error: _error, completion: completion)
                    return
                }

                guard let result = json?["result"] as? [String: Any] else {
                    let tempError = FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("msg_form_sync_failed_saved_locally"))
                    self.saveSectionLocallyAfterFailedPush(ticketId: ticketId, section: section, form: form,
                                                           justScannedSection: justScannedSection,
                                                           error: tempError, completion: completion)
                    return
                }
                var updatedSection = section
                let formOnline = FPForms.init(dict: result, isForLocal: true)
                if !formOnline.hasFormTypeMetadata { formOnline.copyInspectionContext(from: form) }
                
                if let localSection = FPFormDataHolder.shared.getSection(at: sectionIndex){
                    if let serverSection = formOnline.sections?.first(where: { $0.sortPosition == localSection.sortPosition }) as? FPSectionDetails{
                        serverSection.sqliteId = localSection.sqliteId
                        
                        // MARK: Reconcile local ↔ server fields safely
                        var localByObjectId: [Int: NSNumber] = [:]
                        var localBySortPosition: [String: NSNumber] = [:]
                        
                        localByObjectId.reserveCapacity(localSection.fields.count)
                        localBySortPosition.reserveCapacity(localSection.fields.count)
                        
                        // Build lookup tables
                        for field in localSection.fields {
                            guard let sqliteId = field.sqliteId else { continue }
                            if let objectId = field.objectId?.intValue {
                                localByObjectId[objectId] = sqliteId
                            }
                            if let sort = field.sortPosition {
                                localBySortPosition[sort] = sqliteId
                            }
                        }
                        
                        // Attach sqliteId to server fields
                        for i in 0..<serverSection.fields.count {
                            
                            var field = serverSection.fields[i]
                            
                            if let objectId = field.objectId?.intValue,
                               let sqliteId = localByObjectId[objectId] {
                                field.sqliteId = sqliteId
                            }
                            else if let sort = field.sortPosition,
                                    let sqliteId = localBySortPosition[sort] {
                                field.sqliteId = sqliteId
                            }
                            serverSection.fields[i] = field
                        }
                        
                        
                        //make sure assetId field at last---
                        if let index = serverSection.fields.firstIndex(where: {
                            $0.getUIType() == .HIDDEN && $0.name == "assetId"
                        }) {
                            let field = serverSection.fields.remove(at: index)
                            serverSection.fields.append(field)
                        }
                        
                        var sections = FPFormDataHolder.shared.sections ?? []
                        var replaceIndex: Int?
                        
                        if let localObjectId = localSection.objectId {
                            replaceIndex = sections.firstIndex { $0.objectId == localObjectId }
                        }
                        
                        if replaceIndex == nil, let sort = localSection.sortPosition {
                            replaceIndex = sections.firstIndex { $0.sortPosition == sort }
                        }
                        
                        if let idx = replaceIndex {
                            sections[idx] = serverSection
                        } else {
                            sections.append(serverSection)
                        }
                        
                        // Fix: Specifically reconcile the Scanner section's sortPosition if it changed on server
                        if let localScanner = FPFormDataHolder.shared.getScannebleSection(){
                            if let serverScanner = formOnline.sections?.first(where: { $0.objectId == localScanner.objectId }) {
                                localScanner.sortPosition = serverScanner.sortPosition
                                if let scannerIdx = sections.firstIndex(where: { $0.objectId == localScanner.objectId }) {
                                    sections[scannerIdx] = localScanner
                                }
                                // Immediately update local DB for the scanner section to reflect new sortPosition
                                FPSectionDetailsDatabaseManager().updateScannerSortPositionToDB(localScanner)
                            }
                        }
                        
                        FPFormDataHolder.shared.sections = sections
                        
                        updatedSection = serverSection
                    }
                }
                
                if !justScannedSection{
                    //after scanning a section, we should not update all linking
                    let results = assetdbMnger.fetchAssetLinkigDataFor(customForm: form)
                    let formId = NSNumber(value: Int(formOnline.objectId ?? "") ?? 0)
                    
                    for linkdata in results {
                        linkdata.customFormId = formId
                        linkdata.isSyncedToServer = true
                        linkdata.isNotConfirmed = false
                        
                        if linkdata.deleteLinking {
                            assetdbMnger.deleteMappingData(linkdata) { _ in }
                        } else {
                            assetdbMnger.upsert(item: linkdata) { _ in }
                        }
                    }
                }
                
                updatedSection.moduleEntityLocalId = form.sqliteId
                updatedSection.isSyncedToServer = true
                self.upsertDataForPartialSave(ticketId: ticketId, moduleId: FPFormMduleId, section: updatedSection) { form, error in
                    DispatchQueue.main.async {
                        completion(form, error)
                    }
                }
            }
        }
    }
    
    /// Online push failed: keep the user's edit locally and flag form + section as unsynced,
    /// so a later /fp/form/bulk pull cannot overwrite it.
    private class func saveSectionLocallyAfterFailedPush(ticketId: NSNumber,
                                                         section: FPSectionDetails,
                                                         form: FPForms,
                                                         justScannedSection: Bool,
                                                         error: Error?,
                                                         completion: @escaping GetFormWithError) {
        form.isSyncedToServer = false
        section.isSyncedToServer = false
        markFormUnsync(form: form, ticketId: ticketId, moduleId: FPFormMduleId) { _ in
            if !justScannedSection {
                for linkdata in AssetFormLinkingDatabaseManager().fetchAssetLinkigDataFor(customForm: form) {
                    linkdata.isNotConfirmed = false
                    AssetFormLinkingDatabaseManager().upsert(item: linkdata) { _ in }
                }
            }
            section.moduleEntityLocalId = form.sqliteId
            upsertDataForPartialSave(ticketId: ticketId, moduleId: FPFormMduleId, section: section) { _, localSaveError in
                if let localSaveError {
                    let loggerModal = FPLoggerModal()
                    loggerModal.serviceName = FPLogServiceName.database.rawValue
                    loggerModal.loggerName = FPLoggerNames.customForms
                    loggerModal.message = "Failed to save section locally after online push failed"
                    loggerModal.attributes = [
                        "pushError": error?.localizedDescription ?? "",
                        "formSqliteId": form.sqliteId?.stringValue ?? "",
                        "formObjectId": form.objectId ?? "",
                        "sectionSqliteId": section.sqliteId?.stringValue ?? "",
                        "sectionObjectId": section.objectId ?? ""
                    ]
                    loggerModal.error = localSaveError
                    FPDatadogWrapper.shared.sendErrorLog(loggerModal)
                    DispatchQueue.main.async { completion(nil, localSaveError) }
                    return
                }
                DispatchQueue.main.async { completion(nil, error) }
            }
        }
    }


    static func uploadTableAttachments(
        medias: [TableMedia] = [],
        completion: @escaping (_ status: Bool) -> Void
    ) {
        guard FPUtility.isConnectedToNetwork() else {
            completion(true)
            return
        }
        let mediaArray = medias.isEmpty ? FPFormDataHolder.shared.tableMedia : medias
        compressAndUploadTableMedia(tableMediaArray: mediaArray, completion: completion)
    }

    static func uploadTableAttachmentsForCurrentSection(
        section: Int,
        medias: [TableMedia] = [],
        completion: @escaping (_ status: Bool) -> Void
    ) {
        guard FPUtility.isConnectedToNetwork() else {
            completion(true)
            return
        }
        let mediaArray = medias.isEmpty
            ? FPFormDataHolder.shared.tableMedia.filter { $0.parentTableIndex?.section == section }
            : medias
        compressAndUploadTableMedia(tableMediaArray: mediaArray, completion: completion)
    }

    // Two-phase upload for table field media — mirrors compressAndUploadMedia for regular attachments.
    // Phase 1: sequential compression (one UIImage in memory at a time).
    // Phase 2: sliding window uploads (Alamofire streams from disk, no UIImage in memory).
    private static func compressAndUploadTableMedia(
        tableMediaArray: [TableMedia],
        completion: @escaping (_ status: Bool) -> Void
    ) {
        var pendingItems: [(tableMedia: TableMedia, mediaIndex: Int, media: SSMedia)] = []
        for tableMedia in tableMediaArray {
            for (idx, media) in tableMedia.mediaAdded.enumerated() {
                guard fpIsPendingUpload(media) else { continue }
                pendingItems.append((tableMedia: tableMedia, mediaIndex: idx, media: media))
            }
        }
        guard !pendingItems.isEmpty else {
            DispatchQueue.main.async { completion(true) }
            return
        }
        let isCurrentSession = uploadSessionCheck()
        DispatchQueue.main.async {
            compressTableItemsSequentially(pendingItems: pendingItems, isCurrentSession: isCurrentSession) { compressedItems, compressionFailedFileNames in
                let group = DispatchGroup()
                var nextIndex = 0
                var failedCount = pendingItems.count - compressedItems.count
                var failedFileNames = compressionFailedFileNames
                func startNext() {
                    guard isCurrentSession(), nextIndex < compressedItems.count else { return }
                    let item = compressedItems[nextIndex]
                    nextIndex += 1
                    guard let parentIndex = item.tableMedia.parentTableIndex,
                          let childIndex = item.tableMedia.childTableIndex else {
                        failedCount += 1
                        failedFileNames.append(uploadDisplayName(for: item.media))
                        startNext()
                        return
                    }
                    group.enter()
                    postUploadStatusNotification(name: .fpAttachmentUploadDidStart, media: item.media)
                    SSMediaManager.shared.uploadCompressedFile(
                        media: item.media,
                        baseS3URL: s3EnvironmentString,
                        indexPath: parentIndex,
                        index: childIndex.section - 1
                    ) { json, _, _, error, _, _ in
                        DispatchQueue.main.async {
                            defer {
                                startNext()
                                group.leave()
                            }
                            guard isCurrentSession() else { return }
                            if error == nil, let s3URL = json?["s3URL"] as? String, !s3URL.isEmpty,
                               let currentTableMedia = FPFormDataHolder.shared.tableMedia.first(where: {
                                   $0.parentTableIndex == parentIndex &&
                                   $0.childTableIndex == childIndex &&
                                   $0.columnIndex == item.tableMedia.columnIndex &&
                                   $0.formSessionId == item.tableMedia.formSessionId
                               }),
                               let original = item.tableMedia.mediaAdded[safe: item.mediaIndex],
                               currentTableMedia.mediaAdded[safe: item.mediaIndex] == original {
                                FPFormDataHolder.shared.cacheUploadedFile(item.media, serverURL: s3URL)
                                var tempMedia = item.media
                                tempMedia.filePath = nil
                                tempMedia.serverUrl = s3URL
                                var tempTableMedia = currentTableMedia
                                tempTableMedia.mediaAdded[item.mediaIndex] = tempMedia
                                FPFormDataHolder.shared.updateTableFieldValue(media: tempTableMedia, isPostUpload: true)
                            } else {
                                failedCount += 1
                                failedFileNames.append(uploadDisplayName(for: item.media))
                            }
                            postUploadStatusNotification(name: .fpAttachmentUploadDidFinish, media: item.media)
                        }
                    }
                }
                for _ in 0..<min(maxConcurrentUploads, compressedItems.count) { startNext() }
                group.notify(queue: .main) {
                    guard isCurrentSession() else { completion(false); return }
                    if failedCount > 0 { fpShowUploadFailedAlert(count: failedCount, fileNames: failedFileNames) }
                    completion(failedCount == 0)
                }
            }
        }
    }

    private static func compressTableItemsSequentially(
        pendingItems: [(tableMedia: TableMedia, mediaIndex: Int, media: SSMedia)],
        isCurrentSession: @escaping () -> Bool,
        completion: @escaping ([(tableMedia: TableMedia, mediaIndex: Int, media: SSMedia)], [String]) -> Void
    ) {
        guard !pendingItems.isEmpty else { completion([], []); return }
        var result: [(tableMedia: TableMedia, mediaIndex: Int, media: SSMedia)] = []
        var failedFileNames: [String] = []
        result.reserveCapacity(pendingItems.count)
        func compressNext(index: Int) {
            guard isCurrentSession(), index < pendingItems.count else { completion(result, failedFileNames); return }
            let item = pendingItems[index]
            prepareMediaForUpload(item.media, context: "FPFormsServiceManager.compressTableItemsSequentially") { preparedMedia in
                if let preparedMedia {
                    result.append((tableMedia: item.tableMedia, mediaIndex: item.mediaIndex, media: preparedMedia))
                } else {
                    failedFileNames.append(uploadDisplayName(for: item.media))
                }
                compressNext(index: index + 1)
            }
        }
        compressNext(index: 0)
    }

    class func routeToSaveCustomForm(ticketId: NSNumber, isNew: Bool, form: FPForms, setSynced: Bool, assetLinkDetail:[String:Any]? = nil, completion: @escaping GetFormWithError) {
        if isNew || form.objectId == nil{
            let tempForm = form
            tempForm.objectId = nil
            // Generate localClientId if not already set (similar to sqliteId assignment pattern)
            if tempForm.localClientId == nil || tempForm.localClientId?.isEmpty == true {
                tempForm.localClientId = FPUtility.nanoID()
            }
            self.addCustomForm(ticketId: ticketId, form: tempForm, setSynced: setSynced, assetLinkDetail: assetLinkDetail) { result, error in
                self.refreshSavedFormMetadata(result, ticketId: ticketId, error: error, completion: completion)
            }
        } else {
            self.updateCustomForm(ticketId: ticketId, form: form, setSynced: setSynced, assetLinkDetail: assetLinkDetail) { result, error in
                self.refreshSavedFormMetadata(result, ticketId: ticketId, error: error, completion: completion)
            }
        }
    }
    
    private class func refreshSavedFormMetadata(_ form: FPForms?, ticketId: NSNumber, error: Error?, completion: @escaping GetFormWithError) {
        guard error == nil, ZenForms.assetInspectionEnabled, FPUtility.isConnectedToNetwork(),
              let form, form.isSyncedToServer == true, let id = form.objectId else {
            completion(form, error); return
        }
        var params: [String: Any] = ["id": id, "ticketId": ticketId]
        if form.assetTypeId != nil { params["includeAssetFormRows"] = true }
        router.request(.getFPFormDetails(params)) { json, _, _, readError in
            guard readError == nil, let result = json?["result"] as? [String: Any] else {
                completion(form, nil); return
            }
            let latest = FPForms(dict: result, isForLocal: true)
            guard latest.objectId == id else { completion(form, nil); return }
            latest.sqliteId = form.sqliteId
            latest.localClientId = form.localClientId
            latest.isSyncedToServer = true
            if !latest.hasFormTypeMetadata { latest.copyInspectionContext(from: form) }
            FPFormsDatabaseManager().upsert(form: latest, ticketId: ticketId) { _ in completion(latest, nil) }
        }
    }

    class func updateCustomForm(ticketId: NSNumber, form: FPForms, setSynced: Bool, assetLinkDetail:[String:Any]? = nil, completion: @escaping GetFormWithError){
        guard FPUtility.isConnectedToNetwork() else {
            DispatchQueue.global(qos: .utility).async {
                form.isSyncedToServer = false
                self.upsertLocalData(ticketId: ticketId, moduleId: FPFormMduleId, form: form) { form, error in
                    completion(form, error)
                }
            }
            return
        }
        var dictJson = form.getJSONForUpdate()
        if let data = assetLinkDetail, !data.isEmpty, !ZenForms.assetInspectionEnabled || form.formType == .individualAsset {
            dictJson["assetLinkingDetails"] = data
        }
        if let deletedSections = FPFormDataHolder.shared.customForm?.deletedSections, !deletedSections.isEmpty{
            let arrSections = deletedSections.components(separatedBy: ",")
            let delSections = arrSections.compactMap({Int($0)})
            if !delSections.isEmpty{
                dictJson["delete"] = ["section":delSections]
            }
        }
        router.request(.updateCustomForm(dictJson)) { (json, _data, response, _error ) in
            DispatchQueue.global(qos: .utility).async {
                if _error == nil {
                    guard let result = json?["result"] as? [String: Any] else {
                        let tempError = FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("msg_form_sync_failed_saved_locally"))
                        form.isSyncedToServer = false
                        self.upsertLocalData(ticketId: ticketId, moduleId: FPFormMduleId, form: form) { _, _ in
                            completion(nil, tempError)
                        }
                        return
                    }
                    let formOnline = FPForms.init(dict: result,isForLocal: true)
                    if !formOnline.hasFormTypeMetadata { formOnline.copyInspectionContext(from: form) }
                    formOnline.isSyncedToServer = true
                    if ZenForms.assetInspectionEnabled, let skipped = result["groupingSkipped"] as? [String: Any], let message = skipped["message"] as? String {
                        DispatchQueue.main.async {
                            _ = FPUtility.showAlertController(title: FPLocalizationHelper.localize("Form saved"), message: message, completion: nil)
                        }
                    }
                    formOnline.sqliteId = form.sqliteId
                    let results = AssetFormLinkingDatabaseManager().fetchAssetLinkigDataFor(customForm: formOnline)
                    let group = DispatchGroup()
                    for linkdata in results{
                        let updated = linkdata
                        updated.customFormId = NSNumber(value: Int(form.objectId ?? "0") ?? 0)
                        updated.isSyncedToServer = true
                        updated.isNotConfirmed = false
                        if linkdata.deleteLinking{
                            group.enter()
                            AssetFormLinkingDatabaseManager().deleteMappingData(updated){  _ in
                                group.leave()
                            }
                        }else{
                            group.enter()
                            AssetFormLinkingDatabaseManager().upsert(item: updated){  _ in
                                group.leave()
                            }
                        }
                    }
                    if isStaffTechnician{
                        FPFormsServiceManager.preComileFPForm(form: formOnline, ticketID: ticketId.stringValue) {}
                    }
                    self.upsertServerData(ticketId: ticketId, moduleId: FPFormMduleId, localForm: form, serverform: formOnline) { dbform, error in
                        completion(dbform, error)
                    }
                } else {
                    FPUtility.hideHUD()
                    form.isSyncedToServer = false
                    self.upsertLocalData(ticketId: ticketId, moduleId: FPFormMduleId, form: form) { _, _ in
                        completion(nil, _error)
                    }
                }
            }
        }
    }
    
    class func renameCustomForm(form: FPForms, completion: @escaping GetFormWithError) {
        // If no server ID or offline, just update locally
        guard FPUtility.isConnectedToNetwork(), let objectId = Int(form.objectId ?? "") else {
            DispatchQueue.global(qos: .utility).async {
                form.isSyncedToServer = false
                FPFormsDatabaseManager().updateFormName(form: form) { success in
                    completion(success ? form : nil, success ? nil : FPErrorHandler.getError(code: 500, message: FPLocalizationHelper.localize("lbl_Something_went_wrong")))
                }
            }
            return
        }
        var dictJson: [String: Any] = [:]
        dictJson["id"] = objectId
        dictJson["name"] = form.name
        dictJson["displayName"] = form.displayName
        dictJson["templateId"] = form.templateId ?? ""
        router.request(.updateCustomForm(dictJson)) { (json, _, _, _error) in
            DispatchQueue.global(qos: .utility).async {
                guard _error == nil, let result = json?["result"] as? [String: Any] else {
                    completion(nil, _error ?? FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("lbl_Something_went_wrong")))
                    return
                }
                let serverForm = FPForms(dict: result, isForLocal: true)
                serverForm.sqliteId = form.sqliteId
                serverForm.isSyncedToServer = true
                FPFormsDatabaseManager().updateFormName(form: serverForm) { success in
                    completion(success ? serverForm : nil, success ? nil : FPErrorHandler.getError(code: 500, message: FPLocalizationHelper.localize("lbl_Something_went_wrong")))
                }
            }
        }
    }

    class func addCustomForm(ticketId: NSNumber, form: FPForms, setSynced: Bool, assetLinkDetail:[String:Any]? = nil, completion: @escaping GetFormWithError) {
        guard FPUtility.isConnectedToNetwork(), (form.assetId?.int64Value ?? 0) >= 0 else {
            DispatchQueue.global(qos: .utility).async {
                form.isSyncedToServer = false
                form.isActive = true
                self.upsertLocalData(ticketId: ticketId, moduleId: FPFormMduleId, form: form) { form, error in
                    savePendingAssetLinkingsLocally(form: form)
                    completion(form, error)
                }
            }
            return
        }
        let dictJson = form.getJSONForSync()
        var params = [String: Any]()
        params["ticketId"] = ticketId
        if !ZenForms.assetInspectionEnabled || form.formType == .individualAsset {
            if let assetId = form.assetId, assetId.int64Value > 0 { params["assetId"] = assetId }
            if let scheduleId = form.scheduleId, scheduleId.int64Value > 0 { params["scheduleId"] = scheduleId }
        } else if form.formType == .assetType {
            params["assetTypeId"] = form.assetTypeId
        }
        params["fpForm"] = dictJson
        if let data = assetLinkDetail, !data.isEmpty, !ZenForms.assetInspectionEnabled || form.formType == .individualAsset {
            params["assetLinkingDetails"] = data
        }
        router.request(.addCustomForm(params)) { (json, _data, response, _error ) in
            DispatchQueue.global(qos: .utility).async {
                if _error == nil {
                    guard let result = json?["result"] as? [String: Any] else {
                        let tempError = FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("msg_form_sync_failed_saved_locally"))
                        saveNewFormLocallyAfterAddFailure(ticketId: ticketId, form: form, apiError: tempError, completion: completion)
                        return
                    }
                    let formOnline = FPForms.init(dict: result,isForLocal: true)
                    if !formOnline.hasFormTypeMetadata { formOnline.copyInspectionContext(from: form) }
                    formOnline.isSyncedToServer = true
                    if ZenForms.assetInspectionEnabled, let skipped = result["groupingSkipped"] as? [String: Any], let message = skipped["message"] as? String {
                        DispatchQueue.main.async {
                            _ = FPUtility.showAlertController(title: FPLocalizationHelper.localize("Form saved"), message: message, completion: nil)
                        }
                    }
                    
                    // Preserve localClientId if not returned by server
                    if formOnline.localClientId == nil || formOnline.localClientId?.isEmpty == true {
                        formOnline.localClientId = form.localClientId
                    }
                    
                    if isStaffTechnician{
                        FPFormsServiceManager.preComileFPForm(form: formOnline, ticketID: ticketId.stringValue) {}
                    }
                    
                    let results = AssetFormLinkingDatabaseManager().fetchAssetLinkigDataFor(customForm: form)
                    let group = DispatchGroup()
                    for linkdata in results{
                        let updated = linkdata
                        updated.customFormId = NSNumber(value: Int(formOnline.objectId ?? "0") ?? 0)
                        updated.isSyncedToServer = true
                        updated.isNotConfirmed = false
                        group.enter()
                        AssetFormLinkingDatabaseManager().upsert(item: updated){  _ in
                            group.leave()
                        }
                    }
                    
                    
                    for linking in FPFormDataHolder.shared.arrLinkingDB{
                        let updated = linking
                        updated.customFormId = NSNumber(value: Int(formOnline.objectId ?? "0") ?? 0)
                        updated.isNotConfirmed = false
                        group.enter()
                        AssetFormLinkingDatabaseManager().upsert(item: updated) { _ in
                            group.leave()
                        }
                    }
                    FPFormDataHolder.shared.arrLinkingDB = []
                    
                    if let prevSqliteId  = form.sqliteId {
                        FPFormsDatabaseManager().deleteFormBySqliteId(form: form, moduleId: FPFormMduleId, ticketId: ticketId) { _ in
                            FPFormsDatabaseManager().insertForm(form: formOnline, ticketId: ticketId, moduleId: FPFormMduleId) { _ , success in
                                if success {
                                    if let newSqliteId = formOnline.sqliteId, newSqliteId != prevSqliteId {
                                        FPTableDraftDatabaseManager().migrateFormTableDrafts(from: prevSqliteId, to: newSqliteId) {
                                            completion(formOnline, nil)
                                        }
                                    } else {
                                        completion(formOnline, nil)
                                    }
                                }else {
                                    let tempError = FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("lbl_Something_went_wrong"))
                                    completion(nil, tempError)
                                }
                            }
                        }
                    }else {
                        FPFormsDatabaseManager().insertForm(form: formOnline, ticketId: ticketId, moduleId: FPFormMduleId) { _  , _ in
                            completion(formOnline, nil)
                        }
                    }
                } else {
                    FPUtility.hideHUD()
                    if ZenForms.assetInspectionEnabled, form.formType == .assetType,
                       ((response as? HTTPURLResponse)?.statusCode == 409 || (_error as NSError?)?.code == 409) {
                        // One compliance form per asset type per ticket. The server rejects the duplicate, so it is not
                        // kept on the device (a local copy would retry and hit 409 forever); the user opens the existing one.
                        let conflict = assetTypeConflictError(from: _error, ticketId: ticketId)
                        guard (conflict as NSError).domain != assetTypeConflictDomain else {
                            completion(nil, conflict); return
                        }
                        // No id in the 409: find the existing compliance form in the ticket's form list
                        // by asset type (ZD-6175). If it can't be found, the server's message is shown.
                        self.router.request(.getCustomFormsForTicket(["ticketId": ticketId])) { payload, _, _, _ in
                            let rows = payload?["result"] as? [[String: Any]] ?? []
                            let existing = rows.map { FPForms(dict: $0, isForLocal: false) }.first {
                                $0.formType == .assetType && $0.assetTypeId == form.assetTypeId && $0.isDeleted != true
                            }
                            guard let id = existing?.objectId, !id.isEmpty else { completion(nil, conflict); return }
                            completion(nil, NSError(domain: assetTypeConflictDomain, code: 409, userInfo: [
                                NSLocalizedDescriptionKey: FPLocalizationHelper.localize("msg_compliance_form_exists"),
                                "existingAssetTypeFormId": id,
                                "ticketId": ticketId
                            ]))
                        }
                    } else {
                        saveNewFormLocallyAfterAddFailure(ticketId: ticketId, form: form, apiError: _error, completion: completion)
                    }
                }
            }
        }
    }
    
    /// Builds the 409 error for a second compliance form on a ticket. The existing form's id comes from
    /// `error.extras.existingFpFormId`, else from the `(form <id>)` text in the message. Without an id the
    /// server's message is shown as it is.
    class func assetTypeConflictError(from error: Error?, ticketId: NSNumber) -> Error {
        let nsError = error as NSError?
        let message = nsError?.localizedDescription ?? FPLocalizationHelper.localize("lbl_Something_went_wrong")
        guard let id = existingFormId(json: nsError?.userInfo[FPErrorHandler.responseJSONKey] as? [String: Any], message: message) else {
            return FPErrorHandler.getError(code: 409, message: message)
        }
        return NSError(domain: assetTypeConflictDomain, code: 409, userInfo: [
            NSLocalizedDescriptionKey: FPLocalizationHelper.localize("msg_compliance_form_exists"),
            "existingAssetTypeFormId": id,
            "ticketId": ticketId
        ])
    }

    static let assetTypeConflictDomain = "ZenForms.AssetTypeConflict"

    class func existingFormId(json: [String: Any]?, message: String) -> String? {
        let error = (json?["exception"] as? [String: Any])?["error"] as? [String: Any] ?? json?["error"] as? [String: Any]
        let extras = error?["extras"] as? [String: Any] ?? json?["extras"] as? [String: Any]
        if let id = extras?["existingFpFormId"] {
            let text = (id as? NSNumber)?.stringValue ?? "\(id)"
            if !text.isEmpty, text != "<null>" { return text }
        }
        guard let regex = try? NSRegularExpression(pattern: "\\(form (\\d+)\\)"),
              let match = regex.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)),
              let range = Range(match.range(at: 1), in: message) else { return nil }
        return String(message[range])
    }

    /// Add-form API can fail after attachments are already uploaded. Keep the new form locally
    /// as unsynced so the user does not lose form data and the form can retry sync later.
    private class func saveNewFormLocallyAfterAddFailure(ticketId: NSNumber,
                                                         form: FPForms,
                                                         apiError: Error?,
                                                         completion: @escaping GetFormWithError) {
        form.isSyncedToServer = false
        form.isActive = true
        upsertLocalData(ticketId: ticketId, moduleId: FPFormMduleId, form: form) { localForm, localError in
            savePendingAssetLinkingsLocally(form: localForm)
            completion(localForm, apiError ?? localError)
        }
    }
    
    private class func savePendingAssetLinkingsLocally(form: FPForms?) {
        let group = DispatchGroup()
        for linking in FPFormDataHolder.shared.arrLinkingDB{
            let updated = linking
            updated.customFormLocalId = form?.sqliteId
            updated.isNotConfirmed = false
            group.enter()
            AssetFormLinkingDatabaseManager().upsert(item: updated) { _ in
                group.leave()
            }
        }
        FPFormDataHolder.shared.arrLinkingDB = []
    }
    
    
    @objc class func getFPFormTemplates(shouldFetchOnline:Bool, showLoader: Bool, isOnlyActive:Bool, completion:  GetFormsWithError? = nil) {
        getFPFormTemplates(shouldFetchOnline: shouldFetchOnline, showLoader: showLoader, isOnlyActive: isOnlyActive, isBackground: false, completion: completion)
    }

    /// `isBackground`: a refresh the user did not ask for. If it fails, no alert is shown.
    class func getFPFormTemplates(shouldFetchOnline:Bool, showLoader: Bool, isOnlyActive:Bool, isBackground: Bool, completion:  GetFormsWithError? = nil) {
        if showLoader {
            DispatchQueue.main.async {
                FPUtility.showHUDWithLoadingMessage()
            }
        }
        if shouldFetchOnline {
            self.fetchFPFormTemplates(showLoader: showLoader, isBackground: isBackground) { result, error in
                FPUtility.hideHUD()
                // Pass the error on: with asset inspection a failed refresh still returns the saved templates,
                // and the app needs the error to tell it apart from a successful one.
                completion?(result, error)
            }
        }else {
            FPFormsDatabaseManager().fetchFPFormTemplatesFromLocal() { forms in
                FPUtility.hideHUD()
                completion?(forms ?? [], nil)
            }
            
        }
    }
    
    @objc class func fetchFPFormTemplates(showLoader: Bool, completion:  GetFormsWithError? = nil) {
        fetchFPFormTemplates(showLoader: showLoader, isBackground: false, completion: completion)
    }

    class func fetchFPFormTemplates(showLoader: Bool, isBackground: Bool, completion:  GetFormsWithError? = nil) {
        if ZenForms.assetInspectionEnabled {
            getFPFormTemplatesOnline(showLoader: showLoader, forceFullRefresh: true, isBackground: isBackground) { _, error in
                FPFormsDatabaseManager().fetchFPFormTemplatesFromLocal() { forms in
                    completion?(forms ?? [], error)
                }
            }
            return
        }
        if showLoader {
            DispatchQueue.main.async {
                FPUtility.showHUDWithLoadingMessage()
            }
        }
        guard FPUtility.isConnectedToNetwork() else {
            if showLoader {
                FPUtility.hideHUD()
            }
            completion?([FPForms](), nil)
            return
        }
        router.request(.getFPFormTemplates) { (json, _data, response, _error) in
            DispatchQueue.global(qos: .background).async {
                var formTemplatesArray = [FPForms]()
                var localFormTemplatesArray = [FPForms]()
                if _error == nil {
                    guard let results = json?["result"] as? [[String: Any]] else {
                        completion?(formTemplatesArray, nil)
                        return
                    }
                    for item in results {
                        let fpTemplate = FPForms(dict: item, isForLocal: false)
                        fpTemplate.isTemplate = true
                        formTemplatesArray.append(fpTemplate)
                        
                        let localTemplate = FPForms(dict: item, isForLocal: true)
                        localTemplate.isTemplate = true
                        localFormTemplatesArray.append(localTemplate)
                    }
                    
                    if showLoader {
                        FPUtility.hideHUD()
                    }
                    completion?(formTemplatesArray, nil)
                    
                    serialQueueFormTemplatesSave.async {
                        FPFormsDatabaseManager().deleteAllFPFormsFromLocal(ticketId: 0, moduleId: FPFormTemplateModuleId) { success in
                            FPFormsDatabaseManager().insertAllFPForms(forms: localFormTemplatesArray, ticketId: 0, moduleId: FPFormTemplateModuleId) {
                                FPBulkSaveLogScope.flush()
                                self.updateDifferentialMetaAndFetch(isFetching: false, shouldChangeUpdatedAt: true, shouldFetch: false, completion: { _, _ in
                                })
                            }
                        }
                    }
                } else {
                    if showLoader {
                        FPUtility.hideHUD()
                    }
                    if !isBackground {
                        FPUtility.printErrorAndShowAlert(error: _error)
                    }
                    // Always answer the caller (before, it was never called on failure and a sync waiting on it never
                    // finished), with the templates already on the device so a list is not emptied by a failed refresh.
                    FPFormsDatabaseManager().fetchFPFormTemplatesFromLocal() { forms in
                        completion?(forms ?? [], _error)
                    }
                }
            }
        }
    }
    
    class func getPreviousFPForms(customerId: NSNumber, showLoader: Bool, completion: @escaping  (_ customForms: [FPForms]) -> Void) {
        guard FPUtility.isConnectedToNetwork() else {
            completion([FPForms]())
            return
        }
        if showLoader {
            DispatchQueue.main.async {
                FPUtility.showHUDWithLoadingMessage()
            }
        }
        let params = ["serviceAddressId": customerId,"limit":1000]
        router.request(.getPreviousFPForms(params)) { (json, _data, response, error) in
            if showLoader {
                FPUtility.hideHUD()
            }
            var formsArray = [FPForms]()
            if error == nil {
                guard let result = json?["result"] as? [String: Any] else {
                    completion(formsArray)
                    return
                }
                guard let results = result["results"] as? [[String: Any]] else {
                    completion(formsArray)
                    return
                }
                for item in results {
                    formsArray.append(FPForms(dict: item, isForLocal: true))
                }
            } else {
                FPUtility.printErrorAndShowAlert(error: error)
            }
            completion(formsArray)
        }
    }
    
    class func getFPFormDetails(formId: String,ticketId:NSNumber, showLoader: Bool, isUpdateToLocal: Bool = false, includeAssetFormRows: Bool = false, completion: @escaping  (_ form: FPForms) -> Void) {
        guard FPUtility.isConnectedToNetwork() else {
            completion(FPForms())
            return
        }
        if showLoader {
            DispatchQueue.main.async {
                FPUtility.showHUDWithLoadingMessage()
            }
        }
        var params = ["id": formId,"ticketId":ticketId] as [String : Any]
        // Only compliance forms (they have an assetTypeId) get their asset form table rows filled live.
        if ZenForms.assetInspectionEnabled, includeAssetFormRows { params["includeAssetFormRows"] = true }
        router.request(.getFPFormDetails(params)) { json, _, _, error in
            if showLoader {
                FPUtility.hideHUD()
            }
            if error == nil {
                guard let result = json?["result"] as? [String: Any] else {
                    completion(FPForms())
                    return
                }
                if isUpdateToLocal{
                    let localform = FPForms(dict: result, isForLocal: true)
                    FPFormsDatabaseManager().upsert(form: localform, ticketId: ticketId) { _ in
                        completion(localform)
                    }
                }else{
                    let onlineform = FPForms(dict: result, isForLocal: false)
                    completion(onlineform)
                }
               
            } else {
                completion(FPForms())
                FPUtility.printErrorAndShowAlert(error: error)
            }
        }
    }
    
    class func getFPFormUpsertDeleteArray(result:[String:Any], isForTemplate:Bool, isForLocal:Bool) -> ([FPForms],[FPForms]) {
        var fpformArray = [FPForms]()
        var deletedArray = [FPForms]()
        for (key, values) in result {
            guard ["added", "updated", "deleted"].contains(key.lowercased()),
                  let rows = values as? [Any] else { continue }
            for value in rows {
                guard let dictionary = value as? [String: Any] else { continue }
                let item = FPForms(dict: dictionary, isForLocal: isForLocal)
                if isForTemplate {
                    item.isTemplate = true
                }
                if key.lowercased() == "added" ||  key.lowercased() == "updated" {
                    fpformArray.append(item)
                }else {
                    deletedArray.append(item)
                }
            }
        }
        return (fpformArray, deletedArray)
    }
    
    class func deleteCustomForms(ticketId: NSNumber, forms: [FPForms], deleteDeficiencies:Bool, showLoader: Bool, completion: @escaping ((_ success: Bool, _ error: Error?) -> ())) {
        var params = [String: Any]()
        params["ticketId"] = ticketId
        let formIds = forms.compactMap({$0.objectId})
        params["fpFormIds"] = formIds
        params["deleteDeficiencies"] = deleteDeficiencies
        if showLoader{
            DispatchQueue.main.async {
                FPUtility.showHUDWithDeleteMessage()
            }
        }
        router.request(.deleteCustomForms(params)) { (json, _data, response, _error ) in
            if showLoader{
                FPUtility.hideHUD()
            }
            if _error == nil {
                guard let _ = json?["result"] as? [[String: Any]] else {
                    completion(false, FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("lbl_Something_went_wrong")))
                    return
                }
                FPFormsDatabaseManager().deleteFormsByObjectId(forms: forms, moduleId: FPFormMduleId, ticketId: ticketId) {
                    let tid = ticketId.stringValue
                    for form in forms {
                        let fid = form.sqliteId?.stringValue ?? form.localClientId ?? "0"
                        if fid != "0" {
                            FPTableDraftDatabaseManager().deleteAllDraftsForForm(ticketId: tid, formLocalId: fid)
                        }
                    }
                    completion(true, nil)
                }
                completion(true, nil)
            } else {
                completion(false, _error)
            }
        }
    }
    
    class func downloadCustomForm(ticketId: NSNumber, showLoader: Bool, params: [String:Any], completion: @escaping(_ strUrl: String?, Error?) -> ()) {
        if showLoader{
            DispatchQueue.main.async {
                FPUtility.showHUDWithLoadingMessage()
            }
        }
        
        router.request(.downloadCustomForm(params)) { (json, _data, response, _error ) in
            if showLoader{
                FPUtility.hideHUD()
            }
            if _error == nil {
                guard let result = json?["result"] as? [String: Any] else {
                    completion(nil, FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("lbl_Something_went_wrong")))
                    return
                }
                if let location = result["Location"] as? String{
                    completion(location, nil)
                }else if let location = result["location"] as? String{
                    completion(location, nil)
                }
            } else {
                completion(nil, _error)
            }
        }
    }
    
    class func requestDownloadCustomForm(formId: String, params : [String: Any], showLoader: Bool, completion: @escaping ((_ success: Bool, _ error: Error?) -> ()))  {
        if showLoader{
            DispatchQueue.main.async {
                FPUtility.showHUDWithLoadingMessage()
            }
        }
        router.request(.requestDownloadCustomForm(formId, params: params)) { (json, _data, response, _error ) in
            if showLoader{
                FPUtility.hideHUD()
            }
            if _error == nil {
                guard let _ = json?["result"] as? [String: Any] else {
                    let tempError = FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("lbl_Something_went_wrong"))
                    FPUtility.printErrorAndShowAlert(error: tempError)
                    completion(false, _error)
                    return
                }
                completion(true, nil)
            } else {
                completion(false, _error)
            }
        }
    }
    
    class func fetchDownloadStatus(showLoader: Bool, params: [String:Any], completion: @escaping ((_ result: [String:Any]?, _ error: Error?) -> ()))  {
        if showLoader{
            DispatchQueue.main.async {
                FPUtility.showHUDWithLoadingMessage()
            }
        }
        
        router.request(.fetchDownloadStatus(params: params)) { (json, _data, response, _error ) in
            if showLoader{
                FPUtility.hideHUD()
            }
            if _error == nil {
                guard let result = json?["result"] as? [String: Any] else {
                    let tempError = FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("lbl_Something_went_wrong"))
                    // Polled every 20 s by the form list; a reply without a result is not shown to the user.
                    _ = tempError
                    completion(nil, _error)
                    return
                }
                completion(result, nil)
            } else {
                completion(nil, _error)
            }
        }
    }
    
    @objc class func getFPFormTemplatesOnline(showLoader: Bool, forceFullRefresh: Bool = false, isBackground: Bool = false, completion: @escaping GetFormsWithError) {
        if showLoader {
            DispatchQueue.main.async {
                FPUtility.showHUDWithLoadingMessage()
            }
        }
        guard FPUtility.isConnectedToNetwork() else {
            FPFormsDatabaseManager().fetchFPFormTemplatesFromLocal() { forms in
                if showLoader {
                    FPUtility.hideHUD()
                }
                completion(forms ?? [], nil)
            }
            return
        }
        let param = self.getParamFor(item: commonFPFormTemplates)
        let refreshKey = "ZenForms.complianceTemplateTypesV2.\(FPFormsApiName.getCommonTemplates([:]).baseURL.absoluteString).\(strCompanyId)"
        let refreshTypes = ZenForms.assetInspectionEnabled && (forceFullRefresh || !UserDefaults.standard.bool(forKey: refreshKey))
        let options = refreshTypes ? [String: Any]() : (param["options"] as? [String: Any] ?? [:])
        let paramApi:[String: Any] = ["objectsToFetch": param["objectsToFetch"] ?? [String](), "options": options]
        router.request(.getCommonTemplates(paramApi)) { (json, data, response, error) in
            DispatchQueue.global(qos: .utility).async {
                if showLoader {
                    FPUtility.hideHUD()
                }
                if error == nil{
                    guard let result = json?["result"] as? [String: Any] else {
                        self.updateDifferentialMeta(isFetching: false, shouldChangeUpdatedAt: false) {
                            let tempError = FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("lbl_Something_went_wrong"))
                            if !isBackground { FPUtility.printErrorAndShowAlert(error: tempError) }
                            completion([], tempError)
                        }
                        return
                    }
                    
                    guard let fpForms = result[commonFPFormTemplates] else {
                        self.updateDifferentialMeta(isFetching: false, shouldChangeUpdatedAt: false) {
                            let error = FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("lbl_Something_went_wrong"))
                            if !isBackground { FPUtility.printErrorAndShowAlert(error: error) }
                            completion([], error)
                        }
                        return
                    }
                    var preUpdatedAt = ""
                    if !refreshTypes, let options = param["optionsRaw"] as? [String:Any], let updatedAt = options[commonFPFormTemplates] as? String {
                        preUpdatedAt = updatedAt
                    }
                    FPFormsServiceManager.upsertFPFormTemplatesLocallyAndFetchToDisplay(json: ["result": fpForms], updatedAt: preUpdatedAt) { forms, _error in
                        if refreshTypes, _error == nil {
                            UserDefaults.standard.set(true, forKey: refreshKey)
                        }
                        completion(forms, _error)
                    }
                    
                } else {
                    self.updateDifferentialMeta(isFetching: false, shouldChangeUpdatedAt: false) {
                        if !isBackground { FPUtility.printErrorAndShowAlert(error: error) }
                        completion([], error)
                    }
                }
            }
        }
    }
    
    @objc class func getParamFor(item: String) -> [String:Any] {
        var param = [String:Any]()
        var objectsToFetch = [String]()
        var options = [String:Any]()
        var optionsUpdatedAt = [String:Any]()
        let diffMeta = self.getTemplateDifferential(isFetching: true, item: item, shouldClearUpdatedAt: false)
        FPDifferentialMetaDatabaseManager().upsertDifferetialMeta(differentialMeta: diffMeta, shouldChangeUpdatedAt: false) { success, updatedAt in
            objectsToFetch.append(item)
            if updatedAt != "" {
                options[item] = ["updatedAt" : FPUtility.getDateStringWithBySubtractingTimeInterval(sec:5, from:updatedAt)]
            }
            optionsUpdatedAt[item] = updatedAt
        }
        param["objectsToFetch"] = objectsToFetch
        param["options"] = options
        param["optionsRaw"] = optionsUpdatedAt
        return param
    }
    
    @objc class func updateDifferentialMeta(isFetching:Bool, shouldChangeUpdatedAt:Bool, completion: @escaping completionHandler) {
        let diffMeta = self.getTemplateDifferential(isFetching: isFetching, item: commonFPFormTemplates, shouldClearUpdatedAt: false)
        FPDifferentialServiceManager.upsertDifferentialMeta(differentialMeta: diffMeta, shouldChangeUpdatedAt: shouldChangeUpdatedAt) { success, updatedAt in
            completion()
        }
    }
    
    class func getTemplateDifferential(isFetching: Bool, item: String,shouldClearUpdatedAt:Bool) -> FPDifferentialMeta {
        let diff = FPDifferentialMeta()
        diff.apiName = FPFormsApiName.getCommonTemplates([String : Any]()).path
        diff.isFetching = isFetching
        diff.payload = item
        
        if shouldClearUpdatedAt{
            diff.updatedAt = ""
        }else{
            diff.updatedAt = FPUtility.getUTCDateSQLiteQuery(date: Date()) ?? ""
        }
        return diff
    }
    
    @objc class func updateDifferentialMetaAndFetch(isFetching:Bool, shouldChangeUpdatedAt:Bool, shouldFetch:Bool, completion: @escaping GetFormsWithError) {
        let moduldId = FPFormTemplateModuleId
        self.updateDifferentialMeta(isFetching: false, shouldChangeUpdatedAt: true) {
            if shouldFetch {
                FPFormsDatabaseManager().fetchFormsFromLocal(ticketId: 0, moduleId: moduldId) { forms in
                    completion(forms ?? [FPForms](), nil)
                }
            }else {
                completion([FPForms](), nil)
            }
        }
    }
    
    
    @objc class func resetDifferntialMetaFor(commonTemplate:String,completion: @escaping completionHandler) {
        let diffMeta = self.getTemplateDifferential(isFetching: false, item: commonTemplate,shouldClearUpdatedAt: true)
        FPDifferentialServiceManager.upsertDifferentialMeta(differentialMeta: diffMeta, shouldChangeUpdatedAt: true) { success, updatedAt in
            completion()
        }
    }
    
    
    
    @objc class func upsertFPFormTemplatesLocallyAndFetchToDisplay(json: [String: Any]?, updatedAt: String, completion: @escaping GetFormsWithError) {
        var formTemplatesArray = [FPForms]()
        var localFormTemplatesArray = [FPForms]()
        var deletedArray = [FPForms]()
        if updatedAt != "" {
            guard let result = json?["result"] as? [String: Any] else {
                self.updateDifferentialMeta(isFetching: false, shouldChangeUpdatedAt: false) {
                    let tempError = FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("lbl_Something_went_wrong"))
                    FPUtility.printErrorAndShowAlert(error: tempError)
                    completion(formTemplatesArray, tempError)
                }
                return
            }
            (formTemplatesArray, deletedArray) = self.getFPFormUpsertDeleteArray(result: result, isForTemplate: true, isForLocal: false)
            (localFormTemplatesArray, _) = self.getFPFormUpsertDeleteArray(result: result, isForTemplate: true, isForLocal: true)
        } else {
            guard let results = json?["result"] as? [[String: Any]] else {
                self.updateDifferentialMeta(isFetching: false, shouldChangeUpdatedAt: false) {
                    let tempError = FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("lbl_Something_went_wrong"))
                    FPUtility.printErrorAndShowAlert(error: tempError)
                    completion(formTemplatesArray, tempError)
                }
                return
            }
            for dict in results {
                let item = FPForms(dict: dict, isForLocal: false)
                item.isTemplate = true
                formTemplatesArray.append(item)
                
                let localTemplate = FPForms(dict: dict, isForLocal: true)
                localTemplate.isTemplate = true
                localFormTemplatesArray.append(localTemplate)
            }
        }
        
        guard updatedAt != "" else {
            
            FPFormsDatabaseManager().deleteAllFPFormsFromLocal(ticketId: 0, moduleId: FPFormTemplateModuleId) { success in
                FPFormsDatabaseManager().insertAllFPForms(forms: localFormTemplatesArray, ticketId: 0, moduleId: FPFormTemplateModuleId) {
                    self.updateDifferentialMetaAndFetch(isFetching: false, shouldChangeUpdatedAt: true, shouldFetch: false, completion: { results, error in
                        completion(results, error)
                    })
                }
            }
            return
        }
        
        FPFormsDatabaseManager().upsertFormsByObjectId(forms: localFormTemplatesArray, moduleId: FPFormTemplateModuleId, ticketId: 0) {
            if deletedArray.count > 0 {
                FPFormsDatabaseManager().deleteFormsByObjectId(forms: deletedArray, moduleId: FPFormTemplateModuleId, ticketId: 0) {
                    self.updateDifferentialMetaAndFetch(isFetching: false, shouldChangeUpdatedAt: true, shouldFetch: false, completion: { results, error in
                        completion(results, error)
                    })
                }
            }else{
                self.updateDifferentialMetaAndFetch(isFetching: false, shouldChangeUpdatedAt: true, shouldFetch: false, completion: { results, error in
                    completion(results, error)
                })
            }
        }
    }
    
    class func getRecommendationCheckList(recommendation: String,checkListData: [String],completion: @escaping GetCheckListWithError) {
        var summaryParms = [String:Any]()
        summaryParms["deficiency"] = "inspection is been done"
        summaryParms["deficiencyReason"] = recommendation
        summaryParms["checklist"] = checkListData
        summaryParms["actions"] = ["get_covered_checklist"]
        router.request(.getChecklistAndSummary(summaryParms)) { (json, _data, response, _error ) in
            if _error == nil {
                if let result = json?["result"] as? [String:Any]{
                    if let suggestions = result["suggestions"] as? [String:Any], let actions = suggestions["actions"] as? [String:Any]{
                        if let checklist = actions["get_covered_checklist"] as? [String:Any],
                           let answer = checklist["answer"] as? [String:Any],
                           let message = answer["message"] as? [String:Any],
                           let checklist_covered = message["content"] as? String{
                            let dict = checklist_covered.getDictonary()
                            completion(dict, _error)
                        }
                    }
                }
            } else {
                completion([:], _error)
            }
        }
    }
    
    class func getRecommendationSuggestions(reason: String,completion: @escaping GetRecomendationListWithError) {
        var parms = [String:Any]()
        parms["query"] = reason
        router.request(.getRecommendationSuggestions(parms)) { (json, _data, response, _error ) in
            if _error == nil {
                if let result = json?["result"] as? [String:Any]{
                    let result = result["response"] as? [String:Any]
                    let recommendations = result?["recommendations"] as? [String] ?? []
                    completion(recommendations, _error)
                }
            } else {
                completion([], _error)
            }
        }
    }
}

// MARK: - FP Form List Revamp

extension FPFormsServiceManager {
    class func getAllInspectionFormsFor(ticketId: NSNumber, params:[String:Any], showLoader: Bool, completion: @escaping GetInspectionFormsCompletionBlock) {
        router.request(.getInspectionForms(params)) { (json, _data, response, _error) in
            if _error == nil {
                guard let result = json?["result"] as? [String: Any] else {
                    if showLoader {
                        FPUtility.hideHUD()
                    }
                    completion([FPForms](), 0, FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("lbl_Something_went_wrong")))
                    return
                }
                guard let results = result["data"] as? [[String:Any]] else {
                    if showLoader {
                        FPUtility.hideHUD()
                    }
                    completion([FPForms](), 0, FPErrorHandler.getError(code: 401, message: FPLocalizationHelper.localize("lbl_Something_went_wrong")))
                    return
                }
                if let deletedFpFormIds = result["deleted"] as? [NSNumber], !deletedFpFormIds.isEmpty{
                    ZenForms.deleteInspectionFormsByIds(deletedFpFormIds.map{$0.stringValue}, ticketId: ticketId) { }
                }
                let total = result["total"] as? Int ?? 0
                self.processInspectionForms(arrResults: results, total: total, ticketId) { forms, total,  error  in
                    completion(forms, total, error)
                }
            } else {
                if showLoader {
                    FPUtility.hideHUD()
                }
                completion([FPForms](), 0, _error)
            }
        }
    }
    
    class func processInspectionForms(arrResults: [[String: Any]], total:Int, _ ticketId: NSNumber, completion: @escaping GetInspectionFormsCompletionBlock) {
        var arrForms = [FPForms]()
        for item in arrResults {
            arrForms.append(FPForms(dict: item, isForLocal: false))
        }
        if arrForms.count > 0{
            let arrIds = arrForms.map { $0.objectId ?? "0" }
            var params = [String:Any]()
            params["ids"] = arrIds
            params["ticketIds"] = [ticketId]
            self.queryInspectionFormsFor(ticketId: ticketId, params: params, mtotal: total, showLoader: false) { forms, quryTotal, error  in
                completion(forms, quryTotal, error)
            }
        }else{
            completion(arrForms, total, nil)
        }
    }

    class func upsertInspectionFormsFor(ticketId: NSNumber, forms: [FPForms], completion:@escaping (_ forms: [FPForms]?) -> ()) {
        serialQueueBulkInspectionFormsSave.async {
            FPFormsDatabaseManager().insertORUpdate(forms: forms, ticketId: ticketId) { forms in
                FPBulkSaveLogScope.flush()
                DispatchQueue.main.async {
                    completion(forms)
                }
            }
        }
    }
    
    
    class func queryInspectionFormsFor(ticketId: NSNumber, params:[String:Any], mtotal:Int? = 1, showLoader: Bool, completion: @escaping GetInspectionFormsCompletionBlock) {
        
        if showLoader {
            DispatchQueue.main.async {
                FPUtility.showHUDWithLoadingMessage()
            }
        }
        router.request(.queryInspectionForms(params)) { (json, _data, response, _error) in
            if _error == nil {
                guard let results = json?["result"] as? [[String: Any]] else {
                    DispatchQueue.main.async {
                        if showLoader { FPUtility.hideHUD() }
                        completion([], 0, FPErrorHandler.getError(code: 422, message: FPLocalizationHelper.localize("lbl_Something_went_wrong")))
                    }
                    return
                }
                var arrForms = [FPForms]()
                for item in results {
                    arrForms.append(FPForms(dict: item, isForLocal: false))
                }
                self.upsertInspectionFormsFor(ticketId: ticketId, forms: arrForms) { forms in
                    DispatchQueue.main.async {
                        if showLoader { FPUtility.hideHUD() }
                        completion(arrForms, mtotal ?? 1, nil)
                    }
                }
            } else {
                DispatchQueue.main.async {
                    if showLoader { FPUtility.hideHUD() }
                    completion([], 0, _error)
                }
            }
        }
    }
}



