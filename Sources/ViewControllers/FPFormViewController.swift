//
//  FPFormViewController.swift
//  crm
//
//  Created by kuldeep on 14/04/22.
//  Copyright © 2022 SmartServ. All rights reserved.
//

import UIKit
internal import SSMediaManager
internal import TagListView
import MobileCoreServices
import UniformTypeIdentifiers
import Photos
import PhotosUI
internal import IQKeyboardManagerSwift
internal import IQKeyboardToolbarManager
import SwiftUI
import Combine
import ZTAIServices

protocol FPCollectionCellDelegate: AnyObject{
    func reloadCollection()
    func reloadCollectionAt(index:IndexPath)
    func attachFileAtTable(coloumnIndex:Int,tableIndexPath:IndexPath,collectionIndexPath:IndexPath,value:String,key:String)
}


public protocol ZenFormsDelegate: NSObject {
    /// Reload list from local DB. Pass a completion to get a callback when done —
    /// used by the library to sequence dismiss after the list is fully up-to-date.
    func formUpdated(completion: (() -> Void)?)
    func refreshListNeeded(showLoader:Bool)//refresh list from server
    func newFormCancelClicked()
    func addQuickNoteClicked()
    func mixpanelEvent(eventName: String, properties:[String:Any]?)
}


public protocol ZenFormsAssetLinkingDelegate: NSObject {
    func openBarcodeScanner(isOverWriteAsset:Bool, baseVc: UIViewController?, linkedAssets:[[String:NSNumber?]], fieldTemplateId:String?)
    func openScannerField(baseVc: UIViewController?, fieldTemplateId:String?)
    func openAssetList()
    func uploadAssetAndLink(assetLocalId:NSNumber, completion: @escaping ((_ assetObjectId: NSNumber?) -> Void))
    func openAssetDetailsForLinking(serialNumber: String, baseVc: UIViewController?)
}

// A slim rotating-arc spinner for the upload status strip — UIActivityIndicatorView's classic
// tick-mark wheel reads as dated next to this strip's thin-stroke look (progress bar, icon ring
// border). Exposes the same startAnimating()/stopAnimating() API so it's a drop-in replacement.
/// Public, generically-named (not "FP"-prefixed) so any target that already depends on
/// ZenForms can reuse this exact spinner instead of duplicating it or falling back to a
/// plain UIActivityIndicatorView — e.g. `crm`'s shared `FetchingDataView` component.
/// `@IBDesignable`/`@IBInspectable` and a real `init?(coder:)` (not a `fatalError`) so it
/// can also be dropped straight into a XIB as a view's custom class — set Module to
/// "ZenForms", Class to "ZTSpinner" — in any target that depends on this package, not only
/// instantiated in code.
@IBDesignable
public final class ZTSpinner: UIView {
    private let shapeLayer = CAShapeLayer()

    @IBInspectable public var color: UIColor = .systemBlue {
        didSet { shapeLayer.strokeColor = color.cgColor }
    }

    /// Stroke width of the arc. Defaults to 2pt (the original fixed value).
    @IBInspectable public var lineWidth: CGFloat = 2 {
        didSet {
            shapeLayer.lineWidth = lineWidth
            setNeedsLayout()
        }
    }

    /// Mirrors UIActivityIndicatorView's "Animating" XIB checkbox — set to true in
    /// Interface Builder (or in code before the view appears) to have it start spinning
    /// without an explicit `startAnimating()` call.
    @IBInspectable public var animating: Bool = true {
        didSet {
            guard animating != oldValue else { return }
            animating ? startAnimating() : stopAnimating()
        }
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        shapeLayer.fillColor = UIColor.clear.cgColor
        shapeLayer.strokeColor = color.cgColor
        shapeLayer.lineWidth = lineWidth
        shapeLayer.lineCap = .round
        shapeLayer.strokeStart = 0
        shapeLayer.strokeEnd = 0.75
        layer.addSublayer(shapeLayer)
        isHidden = true
        if animating { startAnimating() }
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let radius = min(bounds.width, bounds.height) / 2 - shapeLayer.lineWidth / 2
        shapeLayer.frame = bounds
        shapeLayer.path = UIBezierPath(
            arcCenter: CGPoint(x: bounds.midX, y: bounds.midY),
            radius: max(radius, 0),
            startAngle: 0,
            endAngle: .pi * 2,
            clockwise: true
        ).cgPath
    }

    public func startAnimating() {
        isHidden = false
        animating = true
        guard layer.animation(forKey: "fp.spinner.rotate") == nil else { return }
        let rotation = CABasicAnimation(keyPath: "transform.rotation.z")
        rotation.fromValue = 0
        rotation.toValue = Double.pi * 2
        rotation.duration = 1.2
        rotation.repeatCount = .infinity
        layer.add(rotation, forKey: "fp.spinner.rotate")
    }

    public func stopAnimating() {
        isHidden = true
        animating = false
        layer.removeAnimation(forKey: "fp.spinner.rotate")
    }
}

class FPFormViewController: UIViewController, UINavigationControllerDelegate {
  
    @IBOutlet weak var btnRescan: UIButton!
    @IBOutlet weak var viewBottom: UIView!
    @IBOutlet weak var txtFieldSection: UITextField!
    @IBOutlet weak var formTableView: UITableView!
    @IBOutlet weak var btnPrevious: ZTLIBLoaderButton!
    @IBOutlet weak var btnNext: ZTLIBLoaderButton!
    @IBOutlet weak var btnQuickNote: UIButton!
    @IBOutlet weak var lblTitle: UILabel!
    @IBOutlet weak var imgFormTitleEdit: UIImageView!
    @IBOutlet weak var formNameActivityLoader: UIActivityIndicatorView!

    @IBOutlet var viewTitle: UIView!
    @IBOutlet weak var lblCurrentSectionName: UILabel!
    @IBOutlet weak var imgEditSectionName: UIImageView!
    @IBOutlet weak var viewSectioNameEdit: UIView!
    @IBOutlet weak var btnSectionAutofill: UIButton!

    var ticketId:NSNumber?
    var serviceAddressId:NSNumber?
    
    var customForm:FPForms!
    var isNew: Bool = true
    var isFromHistory = false
    var isAssetEnabled = false
    
    // Weak: the host screen that presents the form owns the delegate side. Strong references kept the presenting screen
    // (and everything it holds) alive for as long as the form controller itself was.
    public weak var delegate: ZenFormsDelegate?
    public weak var linkingDelegate: ZenFormsAssetLinkingDelegate?

    private let util = FPUtility()
        
    var shownAlertForPull = 0
    var section = 0
    /// The section the form last showed, so a refresh of the same section keeps the scroll position.
    private var shownSection = 0
    /// Section chosen on the section picker's wheel. Applied only when Done is tapped, so closing the picker any
    /// other way leaves the form on the section it shows (it used to move `section` without redrawing, and Next
    /// then went past the last section to a blank page).
    private var pickedSection: Int?
    var previousSection = -1
    private var backgroundSaveTask: UIBackgroundTaskIdentifier = .invalid
    private var hasDataChanges: Bool = false

    // MARK: - Section speech autofill (ZTAIServices)
    private var sectionAutofillCoordinator: ZTFormAutofillCoordinator?
    private var sectionAutofillRowIndexByCandidateId: [String: Int] = [:]
    private var sectionAutofillCancellables = Set<AnyCancellable>()
    private var sectionAutofillSheetHostController: UIHostingController<AnyView>?
    private var sectionAutofillBannerHostController: UIHostingController<AnyView>?
    private var sectionAutofillIsLocked = false
    /// True only while the recording screen is up (the one step where the form behind the
    /// sheet can be scrolled). Everywhere else the sheet blocks the form outright.
    private var sectionAutofillIsViewOnly = false
    private var sectionAutofillBaseBottomInset: CGFloat?
    /// The form's cells use the same view-only treatment for "analysed" forms and while
    /// recording. Cell configuration reads this; screen-level logic that depends on
    /// `isAnalysed` itself (save/quick-notes/history) is left alone.
    private var isViewOnlyForm: Bool { isAnalysed || sectionAutofillIsViewOnly || isCurrentSectionReadOnly }
    /// The section on screen has `options.isReadOnly` (template wins): no editing, no table row changes,
    /// no Section Duplicate picker. Its data is still saved unchanged.
    var isCurrentSectionReadOnly: Bool { FPFormDataHolder.shared.getSection(at: section)?.isReadOnly == true }
    /// Tables open view-only for analysed forms and in read-only sections.
    var isTableViewOnly: Bool { isAnalysed || isCurrentSectionReadOnly }
    private var sectionAutofillFieldsInFlight: [FPFormAutofillFieldContext] = []
    /// The section that was visible when autofill was started — captured once at tap time,
    /// not re-read from `self.section` at apply time (which can be much later, after the
    /// whole speech → extract → review flow). The section-lock (see
    /// updateSectionAutofillLock) already prevents `self.section` from changing mid-flow
    /// under normal UI interaction, but writes target this captured value regardless, so
    /// autofill can never land in whatever section happens to be current at apply time.
    private var sectionAutofillTargetSection: Int = 0
    /// Field values from just before the last section autofill Fill, so the toast's Undo can put them back.
    private var sectionAutofillUndoSnapshot: (section: Int, entries: [(row: Int, value: String, reasons: String, isRadio: Bool)])?
    var pickerView: UIPickerView?
    var isAnalysed: Bool = false
    var isPreviousForm: Bool = false
    /// True once this screen may have written a section to the local DB (a section save or an added section).
    var mayHaveSavedSections = false
    /// Field values when the form was opened or last saved, by `fp_itemKey`. See `fp_rememberSavedFields`.
    private var savedFields: [String: FPSavedField] = [:]
    var attachmentIndex:IndexPath?
    var isFileAttachedInIndex = [IndexPath:Bool]()
    var isInitialReload: Bool = true
    /// Set when reloadFormTableSafely() runs while the form is off screen; the reload then happens in viewWillAppear.
    private var needsFormTableReload = false
    var tableAttachementParentIndexPath:IndexPath?
    var tableAttachementChildIndexPath:IndexPath?
    var tableAttachementcoloumnIndex:Int?
    var tableAttachementcoloumnKey:String?
    var isImageOnly:Bool = false
    
    let TEXT_CELL = "text_cell"
    let RADIO_CELL = "radio_cell"
    let TABLE_CELL = "table_cell"
    let SEGMENT_CELL = "segment_cell"
    let FILE_CELL = "file_cell"
    let SIGNATURE_CELL = "signature_cell"
    let SUMMARY_CELL = "summary_cell"
    let LABEL_CELL = "label_cell"
    let CHART_CELL = "chart_cell"
    var isRescan: Bool = false
    fileprivate let fileManager = FileManager.default
    
    var refreshActivityBarButton:UIBarButtonItem?
    var refreshActivityIndicator = UIActivityIndicatorView()
    var isSaveRefreshing:Bool = false{
        didSet {
            setupNavBar()
        }
    }
    @IBOutlet weak var sectionDropDownActivityLoader: UIActivityIndicatorView!
    var barSaveButton:UIBarButtonItem?

    private enum FPUploadStatusScope {
        case all
        case section(Int)
    }

    private var fpUploadStatusContainer: UIView?
    private var fpUploadStatusTitleLabel: UILabel?
    private var fpUploadStatusSubtitleLabel: UILabel?
    private var fpUploadStatusPercentageLabel: UILabel?
    private var fpUploadStatusArrowIconView: UIImageView?
    private var fpUploadStatusSpinner: ZTSpinner?
    private var fpUploadStatusIconRing: ZTSpinner?
    private var fpUploadStatusProgressView: UIProgressView?
    private var fpUploadStatusBottomConstraint: NSLayoutConstraint?
    private var fpUploadStatusScope: FPUploadStatusScope?
    private var fpUploadStatusTotalCount: Int = 0
    private var fpUploadStatusTimer: Timer?
    private var fpActiveUploadNames: [String: Int] = [:]
    private var fpActiveUploadOrder: [String] = []
    private var fpUploadStatusPendingHideWork: DispatchWorkItem?
    private var fpFailedUploadFilePathsForCleanup: [String] = []

    // The reference design's own accent (rgb(11,107,239)) is a brighter blue than this app's
    // actual brand color. Using BT-Primary here instead keeps the strip's spinner/icon/percentage
    // visually consistent with every other loader and button in the app (which all use BT-Primary),
    // rather than introducing a second, slightly-off blue.
    private static let fpUploadDesignBlue = UIColor(named: "BT-Primary") ?? UIColor.systemBlue
    private static let fpUploadDesignInk = UIColor(red: 16/255, green: 18/255, blue: 26/255, alpha: 1)
    private static let fpUploadDesignGray = UIColor(red: 92/255, green: 98/255, blue: 112/255, alpha: 1)

    
    func addSectionPicker() {
        let imgViewForDropDown = UIImageView()
        imgViewForDropDown.frame = CGRect(x: 0, y: 0, width: 30, height: 48)
        imgViewForDropDown.image = UIImage(named: "ic_down_arrow_black")
        // Disable formatting options (Bold, Italic, Underline) in iOS 18+
        txtFieldSection.allowsEditingTextAttributes = false
        txtFieldSection.rightView = imgViewForDropDown
        txtFieldSection.rightViewMode = .always
        txtFieldSection.delegate = self
        txtFieldSection.tag = 1991 /// this added to diferentaite AttachedKeyboardToolBar to nullify global tool bar affetct
        self.pickerView = UIPickerView()
        self.pickerView?.dataSource = self
        self.pickerView?.delegate = self
        txtFieldSection.inputView = pickerView
        // Picker only, nothing is typed: with autocorrect on, UIKit blocks the main thread on tap (BB-14599)
        txtFieldSection.autocorrectionType = .no
        txtFieldSection.spellCheckingType = .no
        // iPad shortcut bar: no undo, redo, paste, B, I or U above the section wheel
        txtFieldSection.inputAssistantItem.leadingBarButtonGroups = []
        txtFieldSection.inputAssistantItem.trailingBarButtonGroups = []
        txtFieldSection.isUserInteractionEnabled = true
    }
    
    
   
    
    fileprivate func setupDropDownView() {
        
        
        let toolbar = UIToolbar()
        toolbar.sizeToFit()
        toolbar.isTranslucent = false

        let appearance = UIToolbarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = .white
        toolbar.standardAppearance = appearance
        toolbar.scrollEdgeAppearance = appearance
        toolbar.compactAppearance = appearance
        
        let doneButton = UIBarButtonItem(title: FPLocalizationHelper.localize("Done"), style:.plain, target: self, action: #selector(onDoneButtonTapped(sender:)))
        
        let flexibleSpace = UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil)
        toolbar.setItems([flexibleSpace,doneButton], animated: false)
        
        let imgViewForDropDown = UIImageView()
        imgViewForDropDown.frame = CGRect(x: 0, y: 0, width: 30, height: 48)
        imgViewForDropDown.image = UIImage(named: "ic_down_arrow_black")
        txtFieldSection.text = FPUtility.getSQLiteCompatibleStringValue(FPFormDataHolder.shared.getFormSections().first?.displayName ?? "", isForLocal: false)
        lblCurrentSectionName.text = txtFieldSection.text
        if(FPFormDataHolder.shared.getSectionCount()>1) {
            addSectionPicker()
        }else{
            txtFieldSection.isUserInteractionEnabled = false
        }
        self.txtFieldSection.inputAccessoryView = toolbar
    }
    
    func registerKeyBoardNotification() {
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillShow), name:UIResponder.keyboardWillShowNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillHide), name:UIResponder.keyboardWillHideNotification, object: nil)
    }
    
    //MARK: - Handle localNotification listeners
    @objc func keyboardWillShow(notification:NSNotification)
    {
        guard let keyboardSize = (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else {
            // if keyboard size is not available for some reason, dont do anything
            return
        }
        let contentInsets = UIEdgeInsets(top: 0.0, left: 0.0, bottom: keyboardSize.height , right: 0.0)
        formTableView.contentInset = contentInsets
        formTableView.scrollIndicatorInsets = contentInsets
    }
    
    @objc func keyboardWillHide(notification:NSNotification) {
        let contentInsets = UIEdgeInsets(top: 0.0, left: 0.0, bottom: 0.0, right: 0.0)
        formTableView.contentInset = contentInsets
        formTableView.scrollIndicatorInsets = contentInsets
    }
    
    fileprivate func setUpTableView() {
        formTableView.register(UINib(nibName: "FPTableCollectionViewCell", bundle: ZenFormsBundle.bundle), forCellReuseIdentifier: TABLE_CELL)
        formTableView.register(UINib(nibName: "FPDropDownTableViewCell", bundle: ZenFormsBundle.bundle), forCellReuseIdentifier: "FPDropDownTableViewCell")
        formTableView.register(UINib(nibName: "ReasonsCollectionViewCell", bundle: ZenFormsBundle.bundle), forCellReuseIdentifier: SEGMENT_CELL)
        formTableView.register(UINib(nibName: "FPFileInputTableViewCell", bundle: ZenFormsBundle.bundle), forCellReuseIdentifier: FILE_CELL)
        formTableView.register(UITableViewCell.self, forCellReuseIdentifier: "FPChartFieldCell")
        formTableView.register(UITableViewCell.self, forCellReuseIdentifier: "FPSignatureFieldCell")
        formTableView.register(UITableViewCell.self, forCellReuseIdentifier: "FPLabelFieldCell")
        formTableView.register(UITableViewCell.self, forCellReuseIdentifier: "FPFileAttachmentFieldCell")
        formTableView.register(UITableViewCell.self, forCellReuseIdentifier: "FPRadioCheckboxFieldCell")
        formTableView.register(UITableViewCell.self, forCellReuseIdentifier: "FPDeficiencySegmentCell")
        formTableView.register(UITableViewCell.self, forCellReuseIdentifier: "FPInputFieldCell")
        
        formTableView.delegate = self
        formTableView.dataSource = self
        formTableView.rowHeight = UITableView.automaticDimension
        formTableView.estimatedRowHeight = 200
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        let form = self.customForm.getCopyOfCustomForm(isTemplate: false)
        if isNew{
            form.objectId = nil
        }
        FPFormDataHolder.shared.resetData()
        // Use localClientId as a stable session identifier that survives crashes and syncs.
        FPFormDataHolder.shared.currentFormSessionId = form.sqliteId?.stringValue ?? form.localClientId ?? UUID().uuidString
        // New session starting — any failed-upload paths tracked belong to whatever form was
        // open before, not this one.
        FPFormDataHolder.shared.failedUploadFilePaths.removeAll()
        FPFormDataHolder.shared.customForm = form
        FPFormDataHolder.shared.getFilesFromValue(form: form)
        btnPrevious.currentView = self.navigationController?.view ?? self.view
        btnNext.currentView = self.navigationController?.view ?? self.view
        
        initializeView()
        fp_setupUploadStatusStrip()
        fp_updateQuickNoteVisibility()
        setupSectionAutofill()
        loadAssetAutoPopulateValues()
        viewBottom.dropShadow()
        viewSectioNameEdit.dropShadow()
        if let ticketID = self.ticketId?.stringValue{
            FPFormsServiceManager.getComputedFields(ticketID: ticketID)
        }
        
        // Capture initial form state for change detection
        DispatchQueue.main.async {
            FPFormDataHolder.shared.captureInitialFormState()
            self.fp_rememberSavedFields()
        }
        
        // Register memory warning observer
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMemoryWarning),
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(fp_attachmentUploadDidStart(_:)),
            name: .fpAttachmentUploadDidStart,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(fp_attachmentUploadDidFinish(_:)),
            name: .fpAttachmentUploadDidFinish,
            object: nil
        )
    }
    private func loadAssetAutoPopulateValues() {
        guard ZenForms.assetInspectionEnabled, !isAnalysed, !isFromHistory,
              let form = FPFormDataHolder.shared.customForm, form.formType == .individualAsset,
              let provider = ZenForms.assetTokenContextProvider else { return }
        // Auto-populate fields are saved with readOnly = true (the user can't type in them), so
        // readOnly must not exclude them: that left every non-date asset token blank. A value that
        // changes while the asset loads is still kept by the `field.value == saved` check below.
        let fields = (form.sections ?? []).filter { !$0.isReadOnly }.flatMap(\.fields).filter {
            $0.getUIType() == .AUTO_POPULATE &&
            FPAssetTokens.sources.contains($0.getOptionsDictionary()?["entityType"] as? String ?? "")
        }
        guard !fields.isEmpty else { return }
        let initial = fields.map { ($0, $0.value) }
        let assetID = form.assetId
        provider(form, ticketId) { [weak self, weak form] context in
            DispatchQueue.main.async {
                guard let self, let form, let context, !self.isAnalysed, !self.isFromHistory,
                      FPFormDataHolder.shared.customForm === form, form.assetId == assetID,
                      !self.isBeingDismissed, self.navigationController?.isBeingDismissed != true else { return }
                let tokens = FPAssetTokens.build(context)
                for (field, saved) in initial where field.value == saved {
                    guard let options = field.getOptionsDictionary(),
                          let source = options["entityType"] as? String,
                          let entity = options["entity"] as? String else { continue }
                    let value = FPAssetTokens.lookup(tokens, source: source, entity: entity)
                    if field.isAssetAutoPopulateDate, value.isEmpty { continue }
                    if field.value != value { self.hasDataChanges = true }
                    field.value = value
                    NotificationCenter.default.post(name: FPAssetTokens.didFillField, object: field)
                }
            }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if needsFormTableReload {
            // A reload was requested while the form was covered (pushed or presented screen): apply it now.
            needsFormTableReload = false
            formTableView.reloadData()
        }
        FPFormsServiceManager.getZenFormConstants()
        setupNavBar()
        IQKeyboardManager.shared.isEnabled = true
        IQKeyboardToolbarManager.shared.isEnabled = true
        if ZenForms.shared.isPoorNetworkCheckEnabled {
            FPUtility.warmNetworkQualityCache()
        }
    }
    
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        IQKeyboardManager.shared.isEnabled = false
        IQKeyboardToolbarManager.shared.isEnabled = false
        fp_hideUploadStatusStrip(animated: false)

        if isMovingFromParent || isBeingDismissed || (navigationController?.isBeingDismissed == true) {
            isFileAttachedInIndex.removeAll()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Synchronously reset the singleton when the form is fully dismissed.
        // Previously this was done with a 0.2-second asyncAfter delay in dismiss(),
        // which could silently skip if the VC was dismissed externally.
        if isBeingDismissed || isMovingFromParent {
            // Snapshot before reset() clears it — deinit (which may run some time later, after
            // ARC finally deallocates this object) needs this session's own failed-upload paths,
            // not whatever the shared holder happens to hold by then.
            fpFailedUploadFilePathsForCleanup = FPFormDataHolder.shared.failedUploadFilePaths
            FPFormDataHolder.shared.reset()
            FPFormDataHolder.shared.clearFormCaches()
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)

        // Scoped to this form's own session — NOT cleanupAllTrackedFailedUploads(), which is a
        // global, unscoped sweep shared with every other feature (Assets, Billing, Deficiency,
        // Notes) using this same tracker. That would delete their still-pending failed uploads
        // too just because this form happened to close. Mirrors the sessionFailedFilePaths
        // pattern those other features already use.
        if !fpFailedUploadFilePathsForCleanup.isEmpty {
            ZenForms.shared.failedFilesTrackingDelegate?.cleanupFailedUploads(filePaths: fpFailedUploadFilePathsForCleanup)
        }
    }
    
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if isInitialReload{
            isInitialReload.toggle()
            reloadFormTableSafely()
        }
        // A small delay so btnSectionAutofill's hidden/visible state (set during
        // refreshSection, which the reloadData() above can still be settling) has
        // finished before this checks it — firing immediately here was found to
        // silently skip the tour on first open (no retry), only to succeed later once
        // something else re-triggered viewDidAppear after layout had settled.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.presentSectionAutofillOnboardingIfNeeded()
        }
    }
    
    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        handleMemoryWarning()
    }
    
    @objc func handleMemoryWarning() {
        // Clear local file attachment tracking
        isFileAttachedInIndex.removeAll()

        // Clear off-screen section data while keeping the current section functional.
        // clearFormCachesUnderPressure also clears tableMedia and tableMediaCache,
        // which the previous clearFormCaches() left untouched — the heaviest caches.
        FPFormDataHolder.shared.clearFormCachesUnderPressure(keepSection: self.section)

        // Clear system caches
        URLCache.shared.removeAllCachedResponses()

        // Force table reload to release cell references and their hosted SwiftUI views
        // if the view is currently visible
        reloadFormTableSafely()
    }

    private func reloadFormTableSafely() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isViewLoaded else { return }
            guard self.view.window != nil else {
                // Off screen: don't reload now, but don't drop it either. viewWillAppear applies it.
                self.needsFormTableReload = true
                return
            }
            self.needsFormTableReload = false
            self.formTableView.reloadData()
        }
    }
    
    func resetLocalVariables(){
        // Reset table attachment context to prevent attachments from previous forms/tickets showing up
        tableAttachementParentIndexPath = nil
        tableAttachementChildIndexPath = nil
        tableAttachementcoloumnIndex = nil
        tableAttachementcoloumnKey = nil
    }
    
    func initializeView() {
        resetLocalVariables()
        self.imgEditSectionName.isHidden = false
        FPFormDataHolder.shared.customForm = self.customForm.getCopyOfCustomForm(isTemplate: false)
        if isNew || isFromHistory{
            FPFormDataHolder.shared.customForm?.objectId = nil
            self.title =  FPFormDataHolder.shared.customForm?.displayName
            self.imgEditSectionName.isHidden = isFromHistory
        }else{
            if self.isAnalysed || self.isFromHistory{
                self.title =  FPFormDataHolder.shared.customForm?.displayName
                self.imgEditSectionName.isHidden = true
            }else{
                self.viewTitle.backgroundColor = .clear
                self.navigationItem.titleView = self.viewTitle
                self.lblTitle.text = FPFormDataHolder.shared.customForm?.displayName
                if isFromCoPILOT{
                    self.lblTitle.textColor = .white
                }
            }
        }
        setupDropDownView()
        setUpTableView()
        handleSectionControlUI()
        util.feedAssetLinkingIfAny(form: FPFormDataHolder.shared.customForm)
    }
    
    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        SCREEN_WIDTH_S = size.width
        DispatchQueue.main.async {
            self.formTableView.reloadData()
        }
    }
    
    
    @objc func onDoneButtonTapped(sender: UIBarButtonItem) {
        if let pickedSection {
            self.section = pickedSection
            self.pickedSection = nil
        }
        if self.txtFieldSection.isFirstResponder {
            self.txtFieldSection.resignFirstResponder()
        }
        self.view.endEditing(true)
        if(self.isAnalysed || self.isFromHistory){
            return self.handleSectionControlUI()
        }
        guard let form = FPFormDataHolder.shared.customForm else {
            return
        }
        
        guard self.validatePartialSectionToSave(sectionIndex: self.previousSection) else {
            self.section =  self.previousSection
            self.previousSection = -1
            return
        }

        let hasPending = self.isNew ? hasPendingMediaUploads() : hasPendingMediaUploadsForSection(self.previousSection)
        if ZenForms.shared.isPoorNetworkCheckEnabled,
           hasPending,
           FPUtility.isConnectedToNetwork() {
            FPUtility.isNetworkPoor { [weak self] isPoor, diagnostic in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if isPoor { self.showPoorNetworkAlert(diagnostic: diagnostic) { self.executeDoneButtonSave(form: form) }; return }
                    self.executeDoneButtonSave(form: form)
                }
            }
            return
        }
        executeDoneButtonSave(form: form)
    }

    private func executeDoneButtonSave(form: FPForms) {
        isRescan = false
        self.btnNext.updateInteraction(isEnabled: false)
        self.btnPrevious.updateInteraction(isEnabled: false)
        self.barSaveButton?.isEnabled = false
        let hasPendingUploads = self.isNew ? hasPendingMediaUploads() : hasPendingMediaUploadsForSection(self.previousSection)
        let uploadScope: FPUploadStatusScope = self.isNew ? .all : .section(self.previousSection)
        fp_showAttachmentUploadStatusIfNeeded(hasPendingUploads, scope: uploadScope)

        self.sectionDropDownActivityLoader.isHidden = false
        self.sectionDropDownActivityLoader.startAnimating()

        if self.isNew{
            if FPUtility.isConnectedToNetwork(){
                self.saveEmptyForm { [weak self] status in
                    if status { self?.handleSectionControlUI(isSectionSaved: true) } else { self?.revertToPreviousSection() }
                }
            }else{
                FPFormsServiceManager.uploadMediasAttached { [weak self] status in
                    if(status){
                        FPFormsServiceManager.uploadTableAttachments { [weak self] isTableAttachmentUploaded in
                            if(isTableAttachmentUploaded){
                                self?.fp_hideUploadStatusStrip()
                                self?.offlinePartialSave(form: form, sectionIndex: self?.previousSection ?? 0) { [weak self] success in
                                    if success { self?.handleSectionControlUI(isSectionSaved: true) } else { self?.revertToPreviousSection() }
                                }
                            }else{
                                self?.revertToPreviousSection()
                            }
                        }
                    }else{
                        self?.revertToPreviousSection()
                    }
                }
            }
            return
        }

        if !self.isNew, form.objectId == nil{

            if FPUtility.isConnectedToNetwork()  {
                //sync form first if not created
                self.continuePartialSave(form: form, isDismiss: false, sectionIndex: self.previousSection) { [weak self] success in
                    if success { self?.handleSectionControlUI(isSectionSaved: true) } else { self?.revertToPreviousSection() }
                }
                return
            }

            guard let formSection = FPFormDataHolder.shared.getProcessedSection(sectionIndex: self.previousSection) else{
                self.stopLoadings()
                return
            }
            FPFormsServiceManager.uploadMediasAttachedForCurrentSection(section: self.previousSection) { [weak self] status in
                guard let self = self else { return }
                if(status){
                    FPFormsServiceManager.uploadTableAttachmentsForCurrentSection(section: self.previousSection) { [weak self] isTableAttachmentUploaded in
                        if(isTableAttachmentUploaded){
                            self?.fp_hideUploadStatusStrip()
                            self?.mayHaveSavedSections = true
                            FPFormsServiceManager.routeToOfflinePartialSaveCustomFormSection(ticketId: self?.ticketId ?? 0, section: formSection, form: form) { [weak self] form, error in
                                guard error == nil else {
                                    FPUtility.printErrorAndShowAlert(error: error)
                                    self?.revertToPreviousSection()
                                    return
                                }
                                self?.fpClearTableDraftsForSection(formSection)
                                self?.handleSectionControlUI(isSectionSaved: true)
                            }
                        }else{
                            self?.revertToPreviousSection()
                        }
                    }
                }else{
                    self.revertToPreviousSection()
                }
            }
            return
        }

        guard FPUtility.isConnectedToNetwork() else {
            self.continuePartialSave(form: form, isDismiss: false, sectionIndex: self.previousSection) { [weak self] success in
                if success { self?.handleSectionControlUI(isSectionSaved: true) } else { self?.revertToPreviousSection() }
            }
            return
        }

        shouldPullSectionFromServer { [weak self] needToPull in
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if needToPull == true, self.shownAlertForPull == 0{
                    self.shownAlertForPull = self.shownAlertForPull + 1
                    _  = FPUtility.showAlertController(title: FPLocalizationHelper.localize("alert_dialog_title"), andMessage: FPLocalizationHelper.localizeWith(args: ["\(form.displayName ?? "")"], key: "msg_form_updated_other_tech_pull_first"), completion: nil, withPositiveAction: FPLocalizationHelper.localize("OK"), style: .default, andHandler: { [weak self] (action) in
                        self?.pullSectionFromServerAndRefresh(sectionIndex: self?.previousSection ?? 0)
                    }, withNegativeAction: nil, style: .default, andHandler: nil)
                }else{
                    self.continuePartialSave(form: form, isDismiss: false, sectionIndex: self.previousSection) { [weak self] success in
                        if success { self?.handleSectionControlUI(isSectionSaved: true) } else { self?.revertToPreviousSection() }
                    }
                }
            }
        }

    }

    // On save failure during the section-picker "Done" flow, self.section has already been advanced
    // to the newly picked index — revert it so we don't leave the picker pointed at an unsaved section.
    private func revertToPreviousSection() {
        self.stopLoadings()
        guard self.previousSection != -1 else { return }
        self.section = self.previousSection
        self.previousSection = -1
        self.handleSectionControlUI()
    }
    
    func setupNavBar() {
        
        self.refreshActivityIndicator.sizeToFit()
        self.refreshActivityIndicator.color = UIColor(named: "BT-Primary") ?? .blue
        self.refreshActivityIndicator.style = .medium
        self.refreshActivityIndicator.hidesWhenStopped = true
        
        if (self.refreshActivityBarButton == nil) {
            self.refreshActivityBarButton =  UIBarButtonItem(customView:refreshActivityIndicator)
        }

        if self.customForm?.isAnalysed == false, isFromHistory == false{
            barSaveButton = UIBarButtonItem(title:FPLocalizationHelper.localize("SAVE"), style:.plain, target: self, action: #selector(saveButtonAction))
            self.navigationItem.rightBarButtonItem = isSaveRefreshing ? self.refreshActivityBarButton! : barSaveButton!
        }else{
            self.navigationItem.rightBarButtonItem = nil
        }
        let leftBarButton = UIBarButtonItem(title: FPLocalizationHelper.localize("Cancel"), style: .plain, target: self, action: #selector(cancelButtonAction))
        self.navigationItem.leftBarButtonItem = leftBarButton
        
        if isSaveRefreshing{
            self.refreshActivityIndicator.startAnimating()
            (self.navigationController?.view ?? self.view)?.isUserInteractionEnabled = false
        }else{
            self.refreshActivityIndicator.stopAnimating()
            (self.navigationController?.view ?? self.view)?.isUserInteractionEnabled = true
        }
    }
    
    //MARK: - ViewController button actions
    
    @IBAction func btnEditCurrentSectionDisplayNameAction(_ sender: UIButton) {
        if self.isAnalysed || self.isFromHistory || self.isCurrentSectionReadOnly{
            return
        }
        showRenameCurrentSection()
    }
    
    @IBAction func didTapRescan(_ sender: Any) {
        self.delegate?.mixpanelEvent(eventName: "RESCAN_SECTION_CLICKED", properties: nil)
        _ = FPUtility.showAlertController(title: FPLocalizationHelper.localize("alert_dialog_title"), andMessage: FPLocalizationHelper.localize("msg_asset_already_linked_section"), completion: nil, withPositiveAction: FPLocalizationHelper.localize("Yes"), style: .default, andHandler: { (action) in
            self.isRescan = true
            UserDefaults.currentScannerSectionId = FPFormDataHolder.shared.getScannebleSection()?.objectId
            self.linkingDelegate?
                .openBarcodeScanner(
                    isOverWriteAsset: true,
                    baseVc: self,
                    linkedAssets: [],
                    fieldTemplateId:nil
                )
        }, withNegativeAction: FPLocalizationHelper.localize("No"), style: .default, andHandler: nil)
    }
    
    @IBAction func btnEditNameDidTap(_ sender: UIButton) {
        self.showRenamePopup()
    }
    
    @IBAction func previousButtonAction(_ sender: UIButton) {
        self.view.endEditing(true)
        self.delegate?.mixpanelEvent(eventName: "FORM_PREVIOUS_CLICKED", properties: nil)
        if(self.isAnalysed || self.isFromHistory){
            return showPreviousSection()
        }
        guard let form = FPFormDataHolder.shared.customForm else {
            return
        }
        
        guard self.validatePartialSectionToSave(sectionIndex: self.section) else {
            return
        }

        let hasPending = self.isNew ? hasPendingMediaUploads() : hasPendingMediaUploadsForSection(self.section)
        if ZenForms.shared.isPoorNetworkCheckEnabled,
           hasPending,
           FPUtility.isConnectedToNetwork() {
            FPUtility.isNetworkPoor { [weak self] isPoor, diagnostic in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if isPoor { self.showPoorNetworkAlert(diagnostic: diagnostic) { self.executePreviousSectionSave(form: form) }; return }
                    self.executePreviousSectionSave(form: form)
                }
            }
            return
        }
        executePreviousSectionSave(form: form)
    }

    private func executePreviousSectionSave(form: FPForms) {
        self.btnPrevious.isLoading = true
        self.btnNext.updateInteraction(isEnabled: false)
        self.barSaveButton?.isEnabled = false
        let hasPendingUploads = self.isNew ? hasPendingMediaUploads() : hasPendingMediaUploadsForSection(self.section)
        let uploadScope: FPUploadStatusScope = self.isNew ? .all : .section(self.section)
        fp_showAttachmentUploadStatusIfNeeded(hasPendingUploads, scope: uploadScope)
        
        //edge case where form is not created
        if self.isNew{
            if FPUtility.isConnectedToNetwork(){
                self.saveEmptyForm { status in
                    if status { self.showPreviousSection() }
                }
            }else{
                FPFormsServiceManager.uploadMediasAttached { status in
                    if(status){
                        FPFormsServiceManager.uploadTableAttachments { isTableAttachmentUploaded in
                            if(isTableAttachmentUploaded){
                                self.fp_hideUploadStatusStrip()
                                self.offlinePartialSave(form: form, sectionIndex: self.section) { success in
                                    if success { self.showPreviousSection() }
                                }
                            }else{
                                self.stopLoadings()
                            }
                        }
                    }else{
                        self.stopLoadings()
                    }
                }
            }
            return
        }

        if !self.isNew, form.objectId == nil{
            if FPUtility.isConnectedToNetwork()  {
                //sync form first if not created
                self.continuePartialSave(form: form, isDismiss: false, sectionIndex: self.section) { success in
                    if success { self.showPreviousSection() }
                }
                return
            }

            guard let formSection = FPFormDataHolder.shared.getProcessedSection(sectionIndex: self.section) else{
                self.stopLoadings()
                return
            }
            FPFormsServiceManager.uploadMediasAttachedForCurrentSection(section: self.section) { status in
                if(status){
                    FPFormsServiceManager.uploadTableAttachmentsForCurrentSection(section: self.section) { isTableAttachmentUploaded in
                        if(isTableAttachmentUploaded){
                            self.fp_hideUploadStatusStrip()
                            self.mayHaveSavedSections = true
                            FPFormsServiceManager.routeToOfflinePartialSaveCustomFormSection(ticketId: self.ticketId ?? 0, section: formSection, form: form) { [weak self] form, error in
                                // Called back on a background queue; section state and UI belong on main.
                                DispatchQueue.main.async {
                                    guard error == nil else {
                                        FPUtility.printErrorAndShowAlert(error: error)
                                        self?.stopLoadings()
                                        return
                                    }
                                    self?.fpClearTableDraftsForSection(formSection)
                                    self?.showPreviousSection()
                                }
                            }
                        }else{
                            self.stopLoadings()
                        }
                    }
                }else{
                    self.stopLoadings()
                }
            }
            return
        }

        guard FPUtility.isConnectedToNetwork() else {
            self.continuePartialSave(form: form, isDismiss: false, sectionIndex: self.section) { success in
                if success { self.showPreviousSection() }
            }
            return
        }
        shouldPullSectionFromServer { needToPull in
            DispatchQueue.main.async {
                if needToPull == true, self.shownAlertForPull == 0{
                    self.shownAlertForPull = self.shownAlertForPull + 1
                    _  = FPUtility.showAlertController(title: FPLocalizationHelper.localize("alert_dialog_title"), andMessage: FPLocalizationHelper.localizeWith(args: ["\(form.displayName ?? "")"], key: "msg_form_updated_other_tech_pull_first"), completion: nil, withPositiveAction: FPLocalizationHelper.localize("OK"), style: .default, andHandler: { (action) in
                        self.pullSectionFromServerAndRefresh(sectionIndex: self.section)
                    }, withNegativeAction: nil, style: .default, andHandler: nil)
                }else{
                    self.continuePartialSave(form: form, isDismiss: false, sectionIndex: self.section) { success in
                        if success { self.showPreviousSection() }
                    }
                }
            }
        }

    }
    
    @IBAction func nextButtonAction(_ sender: UIButton) {
        self.view.endEditing(true)
        self.delegate?.mixpanelEvent(eventName: "FORM_NEXT_CLICKED", properties: nil)
        if(self.isAnalysed || self.isFromHistory){
            return showNextSection()
        }
        guard let form = FPFormDataHolder.shared.customForm else {
            return
        }
      
        //stop validating whole form is it may give error to other section and user might not able to reach there
//        if FPUtility.isConnectedToNetwork(), self.isNew{
//            guard self.validateToSave() else {
//                return
//            }
//        }
//
        guard self.validatePartialSectionToSave(sectionIndex: self.section) else {
            return
        }

        let hasPending = self.isNew ? hasPendingMediaUploads() : hasPendingMediaUploadsForSection(self.section)
        if ZenForms.shared.isPoorNetworkCheckEnabled,
           hasPending,
           FPUtility.isConnectedToNetwork() {
            FPUtility.isNetworkPoor { [weak self] isPoor, diagnostic in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if isPoor { self.showPoorNetworkAlert(diagnostic: diagnostic) { self.executeNextSectionSave(form: form) }; return }
                    self.executeNextSectionSave(form: form)
                }
            }
            return
        }
        executeNextSectionSave(form: form)
    }

    private func executeNextSectionSave(form: FPForms) {
        self.btnNext.isLoading = true
        self.btnPrevious.updateInteraction(isEnabled: false)
        self.barSaveButton?.isEnabled = false
        let hasPendingUploads = self.isNew ? hasPendingMediaUploads() : hasPendingMediaUploadsForSection(self.section)
        let uploadScope: FPUploadStatusScope = self.isNew ? .all : .section(self.section)
        fp_showAttachmentUploadStatusIfNeeded(hasPendingUploads, scope: uploadScope)

        if self.isNew{
            if FPUtility.isConnectedToNetwork(){
                self.saveEmptyForm { status in
                    // Save already showed an alert and stopped loading on failure — only advance on success.
                    if status { self.showNextSection() }
                }
            }else{
                FPFormsServiceManager.uploadMediasAttached { status in
                    if(status){
                        FPFormsServiceManager.uploadTableAttachments { isTableAttachmentUploaded in
                            if(isTableAttachmentUploaded){
                                self.fp_hideUploadStatusStrip()
                                self.offlinePartialSave(form: form, sectionIndex: self.section) { success in
                                    if success { self.showNextSection() }
                                }
                            }else{
                                self.stopLoadings()
                            }
                        }
                    }else{
                        self.stopLoadings()
                    }
                }
            }
            return
        }

        if !self.isNew, form.objectId == nil{

            if FPUtility.isConnectedToNetwork()  {
                //sync form first if not created
                self.continuePartialSave(form: form, isDismiss: false, sectionIndex: self.section) { success in
                    if success { self.showNextSection() }
                }
                return
            }

            guard let formSection = FPFormDataHolder.shared.getProcessedSection(sectionIndex: self.section) else{
                self.stopLoadings()
                return
            }
            FPFormsServiceManager.uploadMediasAttachedForCurrentSection(section: self.section) { status in
                if(status){
                    FPFormsServiceManager.uploadTableAttachmentsForCurrentSection(section: self.section) { isTableAttachmentUploaded in
                        if(isTableAttachmentUploaded){
                            self.fp_hideUploadStatusStrip()
                            self.mayHaveSavedSections = true
                            FPFormsServiceManager.routeToOfflinePartialSaveCustomFormSection(ticketId: self.ticketId ?? 0, section: formSection, form: form) { [weak self] form, error in
                                // Called back on a background queue; section state and UI belong on main.
                                DispatchQueue.main.async {
                                    guard error == nil else {
                                        FPUtility.printErrorAndShowAlert(error: error)
                                        self?.stopLoadings()
                                        return
                                    }
                                    self?.fpClearTableDraftsForSection(formSection)
                                    self?.showNextSection()
                                }
                            }
                        }else{
                            self.stopLoadings()
                        }
                    }
                }else{
                    self.stopLoadings()
                }
            }
            return
        }

        guard FPUtility.isConnectedToNetwork() else {
            self.continuePartialSave(form: form, isDismiss: false, sectionIndex: self.section) { success in
                if success { self.showNextSection() }
            }
            return
        }

        shouldPullSectionFromServer { needToPull in
            DispatchQueue.main.async {
                if needToPull == true, self.shownAlertForPull == 0{
                    self.shownAlertForPull = self.shownAlertForPull + 1
                    _  = FPUtility.showAlertController(title: FPLocalizationHelper.localize("alert_dialog_title"), andMessage: FPLocalizationHelper.localizeWith(args: ["\(form.displayName ?? "")"], key: "msg_form_updated_other_tech_pull_first"), completion: nil, withPositiveAction: FPLocalizationHelper.localize("OK"), style: .default, andHandler: { (action) in
                        self.pullSectionFromServerAndRefresh(sectionIndex: self.section)
                    }, withNegativeAction: nil, style: .default, andHandler: nil)
                }else{
                    self.continuePartialSave(form: form, isDismiss: false, sectionIndex: self.section) { success in
                        if success { self.showNextSection() }
                    }
                }
            }
        }
    }
    
    func showNextSection(){
        isRescan = false
        if self.section <= FPFormDataHolder.shared.getSectionCount() - 1{
            self.section += 1
            handleSectionControlUI(isSectionSaved: true)
        }else{
            self.stopLoadings()
        }
    }
    
    func showPreviousSection(){
        isRescan = false
        if self.section > 0{
            self.section -= 1
            self.handleSectionControlUI(isSectionSaved: true)
        }else{
            self.stopLoadings()
        }
    }
    
    /// - Parameter isSectionSaved: true when the user moved to another section and the one they left was saved.
    func handleSectionControlUI(isSectionSaved: Bool = false){
        self.stopLoadings()
        DispatchQueue.main.async {
            if isSectionSaved { self.fp_rememberSavedFields() }
            let sections = FPFormDataHolder.shared.getFormSections()
            if sections.count == 1{
                self.btnPrevious.isHidden = true
                self.btnNext.isHidden = true
                return
            }else{
                self.btnPrevious.isHidden = false
                self.btnNext.isHidden = false
                self.addSectionPicker()
            }
            let sectionFields = FPFormDataHolder.shared.getFieldsIn(section: self.section);
            if let _ = sectionFields
                .firstIndex(where: {$0.getUIType() == .HIDDEN && $0.name == "assetId"}){
                self.btnRescan.isHidden = false
                if self.isAnalysed || self.isFromHistory{
                    self.btnRescan.isHidden = true
                }
            }else{
                self.btnRescan.isHidden = true
            }
            self.handleSectionButtonsInteraction()
            self.refreshSection()
        }
    }
    
    func handleSectionButtonsInteraction(){
        let sections = FPFormDataHolder.shared.getFormSections()
        DispatchQueue.main.async {
            if ZenForms.assetInspectionEnabled {
                self.imgEditSectionName.isHidden = self.isAnalysed || self.isFromHistory || self.isCurrentSectionReadOnly
            }
            self.btnPrevious.updateInteraction(isEnabled: self.section > 0)
            self.btnNext.updateInteraction(isEnabled: self.section < sections.count - 1)
        }
    }

    //MARK: SCANNER Field



    func scannerFieldScanDidComplete(result: String, fieldTemplateId: String?) {
        guard let currentSection = FPFormDataHolder.shared.getSection(at: self.section) else {
            return
        }
        if let fieldIndex = currentSection.fields.firstIndex(where: { $0.getUIType() == .SCANNER && $0.templateId == fieldTemplateId }){
            self.selectedValue(for: self.section, fieldIndex: fieldIndex, pickerIndex: nil, value: result, date: nil, isSectionDuplicationField: currentSection.fields[safe:fieldIndex]?.isSectionDuplicationField ?? false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                self.reloadCollectionAt(index: IndexPath(row: fieldIndex, section: 0))
            }
        }
    }
    
    //MARK: Link Asset to Section
    
    func proceedWithAssetFormLinking(assetData:AssetInspectionData, isScannedResult:Bool, fieldTemplateId: String?){
        self.delegate?.mixpanelEvent(eventName: "SCANNED_ASSET_SECTION", properties: ["assetId": assetData.assetObjectId ?? ""])
        if let assetID = assetData.assetObjectId?.intValue{
            if let addedSectionIndex = FPFormDataHolder.shared.assetAddedAtSection(assetID){
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5,execute: {
                    _ = FPUtility.showAlertController(
                        title: FPLocalizationHelper.localize("msg_asset_inspected"),
                        andMessage: FPLocalizationHelper.localize("msg_asset_inspected_confirmation"),
                        completion: nil,
                        withPositiveAction: FPLocalizationHelper.localize("Yes"),
                        style: .default,
                        andHandler: { action in
                            self.section = addedSectionIndex
                            self.handleSectionControlUI()
                        },
                        withNegativeAction: FPLocalizationHelper.localize("No"),
                        style: .cancel,
                        andHandler: nil
                    )
                    return
                })
                return
            }
        }
        var  scannebleSection = FPFormDataHolder.shared.getSection(at: self.section)
        if(isRescan){
            scannebleSection = FPFormDataHolder.shared.getScannebleSection()
        }
        if let scannebleField = scannebleSection?.fields.first(where: {$0.scannable}), let sectionMappingName = scannebleField.sectionMappingName{
            let assetField = assetData.assetSection?.fields.first(
                where: {$0.name?.lowercased() == sectionMappingName.lowercased()
                })
            var value = assetField?.value
            if(assetField?.name == "assetTypeId"){
                let dropDownOption = assetField?
                    .getDropdownOptions()
                    .first(where: {$0.value == assetField?.value})
                value = dropDownOption?.label
            }
            let sections = FPFormDataHolder.shared
                .getHiddenSections(using: value ?? "")
            if(sections.count>0){
                if let asset = assetData.assetSection{
                    if(!isRescan){
                        self.mayHaveSavedSections = true
                        FPFormDataHolder.shared
                            .addSection(
                                sections.first!,
                                at: section,
                                forAsset: [asset], assetData: assetData,  completion: { status in
                                    self.handleSectionControlUI()
                                    if let _ = FPFormDataHolder.shared.customForm?.objectId{
                                        self.continuePartialSave(
                                            form:  FPFormDataHolder.shared.customForm!,
                                            isDismiss: false,
                                            sectionIndex: self.section+1,
                                            justScannedSection: true) { success in
                                                
                                            }
                                    }else{
                                        //saveForm()
                                    }
                                }
                            )
                    }else{
                        let prevSection = FPFormDataHolder.shared.getSection(at: self.section)
                        self.mayHaveSavedSections = true
                        FPFormDataHolder.shared
                            .updateAssetSection(
                                sections.first!,
                                at: section,
                                forAsset: [asset],
                                assetData: assetData,
                                completion: {
                                    error,
                                    response in
                                    if let section = response as? FPSectionDetails{
                                        //previous section query and update new section
                                        FPFormDataHolder.shared.customForm?.isSyncedToServer = FPUtility.isConnectedToNetwork()
                                        self.deletePreviousAndAddNewSectionAssetLinkIntoDB(assetData: assetData, section:section, prevSection: prevSection)
                                    }
                                    self.handleSectionControlUI()
                                    if let _ = FPFormDataHolder.shared.customForm?.objectId{
                                        self.continuePartialSave(
                                            form:  FPFormDataHolder.shared.customForm!,
                                            isDismiss: false,
                                            sectionIndex: self.section+1) { success in
                                                
                                            }
                                    }else{
                                        //saveForm()
                                    }
                                }
                            )
                    }
                    
                }
            }else{
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: {
                    _  = FPUtility.showAlertController(title: FPLocalizationHelper.localize("error_dialog_title"), message: FPLocalizationHelper.localize("msg_asset_type_not_supported"), viewController: self, completion: nil)
                })
             
            }
        }
    }
    
    func deletePreviousAndAddNewSectionAssetLinkIntoDB(assetData:AssetInspectionData, section:FPSectionDetails?, prevSection:FPSectionDetails?){
        let data = AssetFormMappingData()
        data.assetId = assetData.assetObjectId
        data.assetLocalId = assetData.assetLocalId
        data.isAssetSynced = assetData.isAssetSyncedToServer
        data.customFormId = FPUtility.getNumberValue(FPFormDataHolder.shared.customForm?.objectId)
        data.customFormLocalId = FPFormDataHolder.shared.customForm?.sqliteId ?? 0
        data.formTemplateId = FPFormDataHolder.shared.customForm?.templateId ?? "0"
        data.sectionTemplateId = section?.templateId
        data.sectionLocalId  = section?.sqliteId
        data.sectionId  = section?.objectId
        data.isSyncedToServer = false
        data.addLinking = false
        data.sectionLinking = true
        data.deleteLinking = false
        data.isNotConfirmed = true
        if FPFormDataHolder.shared.customForm?.sqliteId == nil{
            if let indexDel = FPFormDataHolder.shared.arrLinkingDB.firstIndex(where: { data in
                return (data.sectionId == prevSection?.objectId || data.sectionLocalId == prevSection?.sqliteId) && (data.customFormId?.stringValue == FPFormDataHolder.shared.customForm?.objectId || data.customFormLocalId == FPFormDataHolder.shared.customForm?.sqliteId)
            }){
                FPFormDataHolder.shared.arrLinkingDB.remove(at: indexDel)
                FPFormDataHolder.shared.arrLinkingDB.append(data)
            }
        }else{
            AssetFormLinkingDatabaseManager().deletePreviousSectionAsset(formId: FPFormDataHolder.shared.customForm?.objectId, formLocalId: FPFormDataHolder.shared.customForm?.sqliteId?.stringValue, prevSectionId:prevSection?.objectId?.stringValue, prevSectionLocalId: prevSection?.sqliteId?.stringValue){
                success in
                AssetFormLinkingDatabaseManager().insertSectionAsset(item: data) { success in }
            }
        }
    }
    
    //MARK: - Dynamic Section
    
    func proceedToDynamicSection(at sectionIndex:Int, section name:String){
        if let section = FPFormDataHolder.shared.getHiddenDynamicSections(using: name){
            self.addDynamicSection(section: section, at: sectionIndex)
        }
    }
    
    func addDynamicSection(section:FPSectionDetails, at sectionIndex:Int){
        self.mayHaveSavedSections = true
        FPFormDataHolder.shared.addDynamicSection(section, at: sectionIndex) { status in
            self.handleSectionControlUI()
            if let _ = FPFormDataHolder.shared.customForm?.objectId{
                self.continuePartialSave(
                    form:  FPFormDataHolder.shared.customForm!,
                    isDismiss: false,
                    sectionIndex: self.section+1) { success in }
            }
        }
    }
    
    
    //MARK: - Partial Save
    func shouldPullSectionFromServer(completion: @escaping FPFormsServiceManager.successCompletionHandler){
        var needtToPull = false
        if !FPUtility.isConnectedToNetwork(){
            completion(needtToPull)
            return
        }
        guard let localSection = FPFormDataHolder.shared.getSection(at: self.section) else {
            completion(needtToPull)
            return
        }
        
        if checkIfSectionHasScannerOrDuplicateFieldsfor(localSection) {
            completion(needtToPull)
            return
        }
        FPFormsServiceManager.getCustomFPForms(ticketId: self.ticketId ?? 0, serviceAddressId: self.serviceAddressId ?? 0, sectionDelta: true, shouldFetchOnline: true, showLoader: false) { forms in
            if let serverForm = forms.filter({$0.objectId ==  FPFormDataHolder.shared.customForm!.objectId}).first, let serverSection = serverForm.sections?.filter({($0 ).objectId == localSection.objectId}).first as? FPSectionDetails{
                if let localUpdateDate = localSection.updatedAt, let serverUpdateDate = serverSection.updatedAt{
                    let fmt = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
                    if let localUpdatedTime = FPUtility.getDateFrom(localUpdateDate, format: fmt), let serverUpdatedTime = FPUtility.getDateFrom(serverUpdateDate, format: fmt){
                        needtToPull = serverUpdatedTime > localUpdatedTime
                    } // unparsable: don't force a pull that overwrites local edits
                }
                completion(needtToPull)
            }else{
                completion(needtToPull)
            }
        }
    }
    
    func checkIfSectionHasScannerOrDuplicateFieldsfor(_ section: FPSectionDetails) -> Bool {
        var value = false
        for field in section.fields {
            if field.isSectionDuplicationField || field.scannable {
                value = true
                break
            }
        }
        return value
    }
    
    
    func saveCurrentSection(isDismiss:Bool){
        self.view.endEditing(true)
        guard !self.isNew else {
            return
        }
        guard let form = FPFormDataHolder.shared.customForm else {
            return
        }
        guard self.validatePartialSectionToSave(sectionIndex: self.section) else {
            return
        }

        if ZenForms.shared.isPoorNetworkCheckEnabled,
           hasPendingMediaUploadsForSection(self.section),
           FPUtility.isConnectedToNetwork() {
            FPUtility.isNetworkPoor { [weak self] isPoor, diagnostic in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if isPoor { self.showPoorNetworkAlert(diagnostic: diagnostic) { self.executeCurrentSectionSave(form: form, isDismiss: isDismiss) }; return }
                    self.executeCurrentSectionSave(form: form, isDismiss: isDismiss)
                }
            }
            return
        }
        executeCurrentSectionSave(form: form, isDismiss: isDismiss)
    }

    private func executeCurrentSectionSave(form: FPForms, isDismiss: Bool) {
        isSaveRefreshing = true
        self.btnNext.updateInteraction(isEnabled: false)
        self.btnPrevious.updateInteraction(isEnabled: false)
        fp_showAttachmentUploadStatusIfNeeded(hasPendingMediaUploadsForSection(self.section), scope: .section(self.section))
        shouldPullSectionFromServer { needToPull in
            DispatchQueue.main.async {
                if needToPull == true, self.shownAlertForPull == 0{
                    self.shownAlertForPull = self.shownAlertForPull + 1
                    _  = FPUtility.showAlertController(title: FPLocalizationHelper.localize("alert_dialog_title"), andMessage: FPLocalizationHelper.localizeWith(args: ["\(form.displayName ?? "")"], key: "msg_form_updated_other_tech_pull_first"), completion: nil, withPositiveAction: FPLocalizationHelper.localize("OK"), style: .default, andHandler: { (action) in
                        self.pullSectionFromServerAndRefresh(sectionIndex: self.section)
                    }, withNegativeAction: nil, style: .default, andHandler: nil)
                }else{
                    self.continuePartialSave(form: form, isDismiss: isDismiss, sectionIndex: self.section) { success in }
                }
            }
        }
        
    }
    
    func pullSectionFromServerAndRefresh(sectionIndex:Int){
        FPFormsServiceManager.getFPFormDetails(formId: FPFormDataHolder.shared.customForm?.objectId ?? "0", ticketId: self.ticketId ?? 0, showLoader: false, includeAssetFormRows: FPFormDataHolder.shared.customForm?.assetTypeId != nil) { form in
            if let localSection = FPFormDataHolder.shared.getSection(at: sectionIndex){
                if let serverSection = form.sections?.filter({($0 ).objectId == localSection.objectId}).first as? FPSectionDetails{
                    self.shownAlertForPull = 0
                    FPFormDataHolder.shared.sections?[sectionIndex] = serverSection
                    self.refreshFPForm(serverForm: FPFormDataHolder.shared.customForm ?? FPForms(), sectionIndex: sectionIndex, replacedSection: localSection)
                }
            }
            self.stopLoadings()
        }
    }
    
    
    func refreshFPForm(serverForm: FPForms, sectionIndex: Int, replacedSection: FPSectionDetails? = nil) {
        let fpform = serverForm
        fpform.sqliteId = FPFormDataHolder.shared.customForm?.sqliteId

        DispatchQueue.main.async {
            FPUtility.showHUDWithLoadingMessage()
            FPFormDataHolder.shared.resetData()
            FPFormDataHolder.shared.customForm = fpform
            FPFormDataHolder.shared.getFilesFromValue(form: fpform)

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self = self else { return }
                FPFormsDatabaseManager().updateForm(form: fpform, ticketId: self.ticketId ?? 0, moduleId: FPFormMduleId, shouldUpdateBySqliteId: false) { [weak self] _, _ in
                    // Only the pulled section was replaced from the server. Clearing every draft here would
                    // also drop unsaved table rows of other sections, e.g. a duplicated section that has no server copy.
                    if let replacedSection {
                        self?.fpClearTableDraftsForSection(replacedSection)
                    }
                    DispatchQueue.main.async {
                        FPUtility.hideHUD()
                        self?.reloadFormTableSafely()
                    }
                }
            }
        }
    }
    
    func offlinePartialSave(form:FPForms, sectionIndex:Int , completion: @escaping FPFormsServiceManager.successCompletionHandler){
        var isNewForm = false
        if form.sqliteId == nil{
            form.objectId = nil
            isNewForm = true
        }
        DispatchQueue.global(qos: .userInitiated).async {
            form.isSyncedToServer = false
            FPFormsServiceManager.upsertLocalData(ticketId: self.ticketId ?? 0, moduleId: FPFormMduleId, form: form) { fpform, error in
                if error == nil, let nfpform = fpform {
                    DispatchQueue.main.async {
                        if isNewForm{
                            isNewForm = false
                            for linking in FPFormDataHolder.shared.arrLinkingDB{
                                let updated = linking
                                updated.customFormLocalId = nfpform.sqliteId
                                updated.isNotConfirmed = false
                                AssetFormLinkingDatabaseManager().upsert(item: updated) { success in }
                            }
                            FPFormDataHolder.shared.arrLinkingDB = []
                        }
                        self.isNew = false
                        // The local save holds only rows that were applied to a table. Clear a draft only when it
                        // equals what was just saved; a draft with other rows is the only copy and must survive.
                        self.fpClearRedundantTableDrafts()
                        FPFormDataHolder.shared.customForm = nfpform
                        self.delegate?.formUpdated(completion: nil)
                        self.stopLoadings()
                    }
                    completion(true)
                }else {
                    self.stopLoadings()
                    FPUtility.printErrorAndShowAlert(error: error)
                    completion(false)
                }
            }
        }
    }
    
    private func saveCurrentSectionLocallyAfterUploadFailure(form: FPForms, sectionIndex: Int, completion: @escaping () -> Void) {
        // The upload attempt is over (the failed-upload alert is already showing): drop the progress strip now.
        fp_hideUploadStatusStrip(animated: false)
        // Run the completion exactly once, and never leave the screen loading if the local save stalls.
        var finished = false
        let finish: () -> Void = {
            DispatchQueue.main.async {
                guard !finished else { return }
                finished = true
                completion()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: finish)

        // Put the attachments (pending local files and already-uploaded URLs) into the field values first,
        // otherwise the local save below stores the section without them and they are lost on app kill.
        FPFormDataHolder.shared.saveFilesForOfflineSupportPartialSection(
            sectionfiledFiles: FPFormDataHolder.shared.getFiledFilesArrayForSection(section: sectionIndex))

        guard let section = FPFormDataHolder.shared.getProcessedSection(sectionIndex: sectionIndex) else {
            finish()
            return
        }
        self.mayHaveSavedSections = true
        FPFormsServiceManager.routeToOfflinePartialSaveCustomFormSection(ticketId: self.ticketId ?? 0, section: section, form: form) { [weak self] _, error in
            if error == nil {
                self?.untrackPersistedFailedUploadFiles()
            }
            finish()
        }
    }
    
    private func untrackPersistedFailedUploadFiles() {
        let filePaths = FPFormDataHolder.shared.failedUploadFilePaths
        guard !filePaths.isEmpty else { return }
        
        filePaths.forEach { filePath in
            ZenForms.shared.failedFilesTrackingDelegate?.removeFromTracking(filePath: filePath)
        }
        FPFormDataHolder.shared.failedUploadFilePaths.removeAll()
    }
    
    func continuePartialSave(form:FPForms, isDismiss:Bool, sectionIndex:Int, justScannedSection:Bool = false , completion: @escaping FPFormsServiceManager.successCompletionHandler){
        mayHaveSavedSections = true
        if FPUtility.isConnectedToNetwork(),  form.isSyncedToServer == false{
            // Moving between sections must not validate the whole form: a mandatory field in a later
            // section would block the user from ever reaching it. The current section is validated by the
            // caller (validatePartialSectionToSave). Only a full close/save validates every section.
            // The full update sends only unsynced sections, so mark the one being saved. Otherwise its edits are
            // left out of the request and then overwritten by the server's reply.
            FPFormDataHolder.shared.markSectionUnsynced(at: sectionIndex)
            self.saveForm(isDismiss: isDismiss, isRefreshForm: true, validateAllSections: isDismiss) { status in
                completion(status)
            }
            return
        }
        isSaveRefreshing = true
        fp_showAttachmentUploadStatusIfNeeded(hasPendingMediaUploadsForSection(sectionIndex), scope: .section(sectionIndex))
        FPFormsServiceManager.uploadMediasAttachedForCurrentSection(section: sectionIndex) { [weak self] status in
            guard let self = self else { return }
            if(status){
                FPFormsServiceManager.uploadTableAttachmentsForCurrentSection(section: sectionIndex) { [weak self] isTableAttachmentUploaded in
                    guard let self = self else { return }
                    if(isTableAttachmentUploaded){
                        self.fp_hideUploadStatusStrip()
                        guard let formSection = FPFormDataHolder.shared.getProcessedSection(sectionIndex: sectionIndex) else{
                            self.stopLoadings()
                            return
                        }
                        FPUtility.findAssetLinkingsFor(form: form, linkingDelegate: self.linkingDelegate) { [weak self] assetLinkJson in
                            guard let self = self else { return }
                            FPFormsServiceManager.routeToPartialSaveCustomFormSection(ticketId: self.ticketId ?? 0, section: formSection, justScannedSection: justScannedSection, form: form, sectionIndex:sectionIndex, setSynced: false, assetLinkDetail: assetLinkJson) { [weak self] form, error in
                                if error == nil {
                                    self?.fpClearTableDraftsForSection(formSection)
                                    DispatchQueue.main.async { [weak self] in
                                        if isDismiss{
                                            // Full form dismissed — full draft cleanup handled by saveForm (line ~1211)
                                            self?.delegate?.formUpdated(completion: { [weak self] in
                                                self?.dismiss()
                                            })
                                        }else{
                                            self?.stopLoadings()
                                        }
                                    }
                                    completion(true)
                                }else {
                                    DispatchQueue.main.async { [weak self] in
                                        FPUtility.showSaveFailedAlert(error: error)
                                        self?.stopLoadings()
                                    }
                                    completion(false)
                                }
                            }
                        }
                        
                    }else{
                        self.saveCurrentSectionLocallyAfterUploadFailure(form: form, sectionIndex: sectionIndex) {
                            self.stopLoadings()
                            completion(false)
                        }
                    }
                }
            }else{
                self.saveCurrentSectionLocallyAfterUploadFailure(form: form, sectionIndex: sectionIndex) {
                    self.stopLoadings()
                    completion(false)
                }
            }
        }
    }
    
    func validatePartialSectionToSave(sectionIndex:Int) -> Bool {
        // Same (sorted, visible) section list the UI and getProcessedSection use, so the section being
        // validated is the one that is sent to the server.
        if let currentSection = FPFormDataHolder.shared.getSection(at: sectionIndex) {
            for fieldItem in currentSection.fields {
                if fieldItem.mandatory, fieldItem.needToCheckMandatoryFlag(), (fieldItem.value == nil || fieldItem.value?.isEmpty ?? false) {
                    _  = FPUtility.showAlertController(title: FPLocalizationHelper.localize("lbl_Data_required"), message: "\(fieldItem.displayName ?? "")", completion: nil)
                    return false
                }else if fieldItem.getUIType() == .BUTTON_RADIO{
                  //  if fieldItem.mandatory,
                    if let value = fieldItem.value?.lowercased(), fieldItem.openDeficencySelectedOption(value: value) == true, let reasnDict = fieldItem.reasons?.getArray().first as? [String:Any] {
                        if reasnDict["description"] == nil || (reasnDict["description"] as? String)?.isEmpty == true{
                            _  = FPUtility.showAlertController(title: FPLocalizationHelper.localize("error_dialog_title"), message: FPLocalizationHelper.localize("msg_select_reasons_all_deficiencies"), completion: nil)
                            return false
                        }
                    }
                }
            }
        }
        return true
    }
    
    
    //MARK: - Navigation bar button actions
    
    @IBAction func btnQuickNoteDidTap(_ sender: UIButton) {
        delegate?.addQuickNoteClicked()
    }
    
    @objc func saveButtonAction() {
        self.view.endEditing(true)
        self.delegate?.mixpanelEvent(eventName: "FORM_SAVE_CLICKED", properties: nil)
        if self.view.subviews.last?.tag == 1991{
            //means TableAttachementView is showing so first dismiss it then save  so ignoring save action
            return
        }
        
        // Wait briefly for keyboard to dismiss and text fields to commit their values
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            self.performSaveAction()
        }
    }
    
    private func performSaveAction() {
        if self.isNew {
            if(isPreviousForm){
                guard self.validateToSave() else {
                    return
                }
                showRenamePopup()
            }else{
                saveForm()
            }
        }else{
            if FPUtility.isConnectedToNetwork(), FPFormDataHolder.shared.customForm?.objectId == nil{
                self.saveForm()
            }else{
                // For existing forms, check if there are any changes
                if !FPFormDataHolder.shared.hasFormChanged() {
                    // No changes detected - just dismiss without saving
                    self.closeWithoutSaving()
                    return
                }
                saveCurrentSection(isDismiss: true)
            }
        }
    }
    
    func saveForm(isDismiss:Bool = true, isRefreshForm:Bool = false, validateAllSections:Bool = true, completion: ((_ status:Bool)->Void)? = nil){
        self.view.endEditing(true)
        guard !validateAllSections || self.validateToSave() else {
            stopLoadings()
            completion?(false)
            return
        }

        if ZenForms.shared.isPoorNetworkCheckEnabled,
           hasPendingMediaUploads(),
           FPUtility.isConnectedToNetwork() {
            FPUtility.isNetworkPoor { [weak self] isPoor, diagnostic in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if isPoor { self.showPoorNetworkAlert(diagnostic: diagnostic) { self.proceedSaveForm(isDismiss: isDismiss, isRefreshForm: isRefreshForm, completion: completion) }; return }
                    self.proceedSaveForm(isDismiss: isDismiss, isRefreshForm: isRefreshForm, completion: completion)
                }
            }
            return
        }
        proceedSaveForm(isDismiss: isDismiss, isRefreshForm: isRefreshForm, completion: completion)
    }

    private func proceedSaveForm(isDismiss: Bool, isRefreshForm: Bool, completion: ((_ status:Bool)->Void)?) {
        let snapshotFormLocalId = FPFormDataHolder.shared.customForm?.sqliteId?.stringValue
                                  ?? FPFormDataHolder.shared.customForm?.localClientId

        isSaveRefreshing = true

        self.btnNext.updateInteraction(isEnabled: false)
        self.btnPrevious.updateInteraction(isEnabled: false)
        fp_showAttachmentUploadStatusIfNeeded(hasPendingMediaUploads(), scope: .all)
        
        DispatchQueue.main.asyncAfter(deadline: .now()+0.25, execute: { [weak self] in
            FPFormsServiceManager.uploadMediasAttached { [weak self] status in
                guard let self = self else { return }
                if(status){
                    FPFormsServiceManager.uploadTableAttachments { [weak self] isTableAttachmentUploaded in
                        guard let self = self else { return }
                        if(isTableAttachmentUploaded){
                            self.fp_hideUploadStatusStrip()
                            guard let form = FPFormDataHolder.shared.getProcessedForm(isNew:  self.isNew) else {
                                self.stopLoadings()
                                return
                            }
                            FPUtility.findAssetLinkingsFor(form: form, linkingDelegate: self.linkingDelegate) { [weak self] assetLinkJson in
                                guard let self = self else { return }
                                FPFormsServiceManager.routeToSaveCustomForm(ticketId:self.ticketId ?? 0, isNew: self.isNew, form:form , setSynced: false, assetLinkDetail: assetLinkJson) { [weak self] serverForm, error in
                                    if error == nil {
                                        let clearId = serverForm?.sqliteId?.stringValue ?? snapshotFormLocalId
                                        self?.fpClearAllTableDrafts(formLocalId: clearId)
                                    }
                                    // This callback arrives on a background queue. FPFormDataHolder.shared is a
                                    // struct the main thread reads all the time, so writing it here raced those
                                    // reads and over-released the old form (SIGABRT in customForm.setter).
                                    DispatchQueue.main.async { [weak self] in
                                        if error == nil {
                                            // Update session ID to use sqliteId if it became available after save
                                            FPFormDataHolder.shared.updateSessionIdWithSqliteId()

                                            if isDismiss{
                                                if let self = self {
                                                    if form.objectId == nil {
                                                        // New form: stop loader, then refresh list + dismiss.
                                                        self.stopLoadings()
                                                        self.delegate?.refreshListNeeded(showLoader: isDismiss)
                                                        self.dismiss()
                                                    } else {
                                                        // Existing form: keep loader running while the host fetches local DB.
                                                        self.delegate?.formUpdated(completion: { [weak self] in
                                                            self?.dismiss()
                                                        })
                                                    }
                                                }
                                            } else {
                                                self?.stopLoadings()
                                            }
                                            if isRefreshForm, let serverForm = serverForm{
                                                let fpform = serverForm
                                                fpform.isSyncedToServer = true
                                                fpform.sqliteId = FPFormDataHolder.shared.customForm?.sqliteId
                                                let sortedSection = serverForm.sections?.sorted(by:{$0.sortPosition ?? "" < $1.sortPosition ?? ""}) ?? []
                                                fpform.sections = []
                                                fpform.sections?.append(contentsOf: sortedSection)
                                                FPFormDataHolder.shared.customForm = fpform
                                            }
                                            completion?(true)
                                        }else {
                                            self?.stopLoadings()
                                            FPUtility.showSaveFailedAlert(error: error)
                                            completion?(false)
                                        }
                                    }
                                }
                            }
                        }else{
                            self.saveFormOfflineForTable { _ in
                                DispatchQueue.main.async {
                                    self.stopLoadings()
                                    completion?(false)
                                }
                            }
                        }
                    }
                }else{
                    self.saveFormOfflineForTable { _ in
                        DispatchQueue.main.async {
                            self.stopLoadings()
                            completion?(false)
                        }
                    }
                }
            }
        })
    }
    
    
    private func renameForm(name: String) {
        guard let currentForm = FPFormDataHolder.shared.customForm else { return }

        let previousName = currentForm.name
        let previousDisplayName = currentForm.displayName

        let performRename: (FPForms) -> Void = { [weak self] form in
            guard let self = self else { return }
            form.name = name
            form.displayName = name
            FPFormsServiceManager.renameCustomForm(form: form) { [weak self] renamedForm, renameError in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.stopLoadings()
                    if renameError == nil {
                        if let renamedForm = renamedForm {
                            FPFormDataHolder.shared.customForm = renamedForm
                        }
                        self.delegate?.formUpdated(completion: { [weak self] in
                            self?.dismiss()
                        })
                    } else {
                        FPUtility.printErrorAndShowAlert(error: renameError)
                    }
                }
            }
        }

        guard let formToUpdateSections = FPFormDataHolder.shared.getProcessedForm(isNew: self.isNew) else {
            performRename(currentForm)
            return
        }

        let hasUnsyncedSections = !formToUpdateSections.getSectionsArray(isUpdate: true).isEmpty
        let hasDeletedSectionDelta = !(formToUpdateSections.deletedSections?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty ?? true)

        if !hasUnsyncedSections && !hasDeletedSectionDelta {
            performRename(currentForm)
            return
        }

        formToUpdateSections.name = previousName
        formToUpdateSections.displayName = previousDisplayName

        self.continuePartialSave(form: formToUpdateSections, isDismiss: false, sectionIndex: self.section) { success in
            guard success else { return }

            DispatchQueue.main.async { [weak self] in
                self?.imgFormTitleEdit.isHidden = true
                self?.formNameActivityLoader.isHidden = false
                self?.formNameActivityLoader.startAnimating()
            }
            
            performRename(FPFormDataHolder.shared.customForm ?? formToUpdateSections)
        }
    }

    func saveFormOfflineForTable( completion: ((_ status:Bool)->Void)? = nil){
        // The upload attempt is over (the failed-upload alert is already showing): drop the progress strip now.
        fp_hideUploadStatusStrip(animated: false)
        // Put the attachments (pending local files and already-uploaded URLs) into the field values first,
        // otherwise the local save stores the form without them and they are lost on app kill.
        FPFormDataHolder.shared.saveFilesForOfflineSupport()
        guard let form = FPFormDataHolder.shared.getProcessedForm(isNew:  self.isNew) else {
            completion?(false)
            return
        }
        FPUtility.findAssetLinkingsFor(form: form, linkingDelegate: self.linkingDelegate) { [weak self] assetLinkJson in
            guard let self = self else { return }
            DispatchQueue.global(qos: .utility).async {
                // Generate localClientId if not already set (similar to sqliteId assignment pattern)
                if form.localClientId == nil || form.localClientId?.isEmpty == true {
                    form.localClientId = FPUtility.nanoID()
                }
                form.isSyncedToServer = false
                form.isActive = true
                FPFormsServiceManager.upsertLocalData(ticketId: self.ticketId ?? 0, moduleId: FPFormMduleId, form: form) { form, error in
                    // The database calls back on a background queue; FPFormDataHolder.shared is only safe to
                    // change on the main thread (see proceedSaveForm).
                    DispatchQueue.main.async {
                        FPFormDataHolder.shared.updateSessionIdWithSqliteId()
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
                        FPFormDataHolder.shared.customForm = form
                        self.isNew = false
                        if error == nil {
                            // Only forget the failed files once they are safely recorded locally.
                            self.untrackPersistedFailedUploadFiles()
                            // The whole form is on the device now, so Cancel must not list these values as lost.
                            self.fp_rememberSavedFields()
                        }
                        completion?(error == nil)
                    }
                }
            }
            return
        }
    }
    
    func saveEmptyForm(completion:@escaping(_ status:Bool)->Void){
        self.view.endEditing(true)
        let snapshotFormLocalId = FPFormDataHolder.shared.customForm?.sqliteId?.stringValue
                                  ?? FPFormDataHolder.shared.customForm?.localClientId
        isSaveRefreshing = true
        fp_showAttachmentUploadStatusIfNeeded(hasPendingMediaUploads(), scope: .all)
        DispatchQueue.main.asyncAfter(deadline: .now()+0.25, execute: {
            FPFormsServiceManager.uploadMediasAttached { status in
                if(status){
                    FPFormsServiceManager.uploadTableAttachments { isTableAttachmentUploaded in
                        if(isTableAttachmentUploaded){
                            self.fp_hideUploadStatusStrip()
                            guard let form = FPFormDataHolder.shared.getProcessedForm(isNew:  self.isNew) else {
                                self.stopLoadings()
                                return
                            }
                            FPUtility.findAssetLinkingsFor(form: form, linkingDelegate: self.linkingDelegate) { assetLinkJson in
                                FPFormsServiceManager.routeToSaveCustomForm(ticketId:self.ticketId ?? 0, isNew: self.isNew, form:form , setSynced: false, assetLinkDetail: assetLinkJson) { [weak self]  serverForm, error in
                                    DispatchQueue.main.async {
                                        self?.stopLoadings()
                                        if error == nil {
                                            self?.fpClearAllTableDrafts(formLocalId: snapshotFormLocalId)
                                            FPFormDataHolder.shared.customForm = serverForm
                                            // Update session ID to use sqliteId if it became available after save
                                            FPFormDataHolder.shared.updateSessionIdWithSqliteId()
                                            self?.customForm = serverForm
                                            self?.isNew = false
                                            self?.delegate?.refreshListNeeded(showLoader: false)
                                            completion(true)
                                        }else{
                                            FPUtility.showSaveFailedAlert(error: error)
                                            completion(false)
                                        }
                                    }
                                }
                            }
                        }else{
                            self.stopLoadings()
                            completion(false)
                        }
                    }
                }else{
                    self.stopLoadings()
                    completion(false)
                }
            }
        })
    }
    
    func stopLoadings(){
        DispatchQueue.main.async {
            self.isSaveRefreshing = false
            self.btnNext.isLoading = false
            self.btnPrevious.isLoading = false
           
            self.barSaveButton?.isEnabled = true
            self.handleSectionButtonsInteraction()
            
            self.imgFormTitleEdit.isHidden = false
            self.formNameActivityLoader.stopAnimating()

            self.sectionDropDownActivityLoader.stopAnimating()
            self.fp_hideUploadStatusStrip(animated: false)

        }
    }
    
    func showRenameCurrentSection(){
        let alertController = UIAlertController(
            title: FPLocalizationHelper.localize("lbl_Rename_Section"),
            message: nil,
            preferredStyle: .alert)
        alertController.addTextField(configurationHandler: { [self] textField in
            textField.placeholder = FPLocalizationHelper.localize("lbl_Name")
            textField.text = FPFormDataHolder.shared.getFormSections()[safe:self.section]?.displayName
            textField.textColor = .blue
            textField.clearButtonMode = .whileEditing
        })
        alertController.addAction(UIAlertAction(title: FPLocalizationHelper.localize("OK"), style: .default, handler: { action in
            let textField =  alertController.textFields?.first
            alertController.dismiss(animated: true) {
                if let strName = textField?.text, !strName.trim.isEmpty {
                    let textCount = strName.trim.count
                    if UserDefaults.libCurrentLanguage.contains(LIB_ENGLISH_LANGUAGE_CODE),strName.rangeOfCharacter(from: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLKMNOPQRSTUVWXYZ _0123456789-.()").inverted) != nil{
                        let invalidNameAlert = UIAlertController(title: FPLocalizationHelper.localize("Invalid_Name"),
                                                                 message: FPLocalizationHelper.localize("msg_plsNoEnterSpecialChars"),
                                                                 preferredStyle: .alert)
                        invalidNameAlert.addAction(UIAlertAction(title: FPLocalizationHelper.localize("OK"), style: .default) { _ in
                            self.showRenameCurrentSection()
                        })
                        invalidNameAlert.applyLegacyActionSheetStyle()
                        self.present(invalidNameAlert, animated: true, completion: nil)
                    }else if textCount > 256{
                        let fileNameTooLongAlert = UIAlertController(title: FPLocalizationHelper.localize("error_dialog_title"),
                                                                     message: FPLocalizationHelper.localize("msg_enterShortfileName"),
                                                                     preferredStyle: .alert)
                        fileNameTooLongAlert.addAction(UIAlertAction(title: FPLocalizationHelper.localize("OK"), style: .default) { _ in
                            self.showRenameCurrentSection()
                        })
                        fileNameTooLongAlert.applyLegacyActionSheetStyle()
                        self.present(fileNameTooLongAlert, animated: true, completion: nil)
                    }else{
                        if let section = FPFormDataHolder.shared.getFormSections()[safe:self.section] {
                            section.displayName = strName
                            FPSectionDetailsDatabaseManager().updateSectionDisplayNameToDB(section)
                        }
                        self.refreshSection(isSectionNameRefresh: true)
                    }
                }else{
                    let invalidNameAlert = UIAlertController(title: FPLocalizationHelper.localize("error_dialog_title"),
                                                             message: FPLocalizationHelper.localize("Invalid_Name"),
                                                             preferredStyle: .alert)
                    invalidNameAlert.addAction(UIAlertAction(title: FPLocalizationHelper.localize("OK"), style: .default) { _ in
                        self.showRenameCurrentSection()
                    })
                    invalidNameAlert.applyLegacyActionSheetStyle()
                    self.present(invalidNameAlert, animated: true, completion: nil)
                }
            }
        }))
        alertController.addAction(.init(title: FPLocalizationHelper.localize("Cancel"), style: .cancel, handler: { action in
            alertController.dismiss(animated: true)
        }))
        alertController.applyLegacyActionSheetStyle()
        self.present(alertController, animated: true)
    }
    
    func showRenamePopup(){
        let alertController = UIAlertController(
            title: FPLocalizationHelper.localize("lbl_Rename_Form"),
            message: FPLocalizationHelper.localize("msg_noEnterSpecialChars"),
            preferredStyle: .alert)
        alertController.addTextField(configurationHandler: { [self] textField in
            textField.placeholder = FPLocalizationHelper.localize("lbl_Name")
            textField.text = self.customForm.displayName
            textField.textColor = .blue
            textField.clearButtonMode = .whileEditing
        })
        
        alertController.addAction(UIAlertAction(title: FPLocalizationHelper.localize("OK"), style: .default, handler: { action in
            let textField =  alertController.textFields?.first
            alertController.dismiss(animated: true) {
                if let strName = textField?.text, !strName.trim.isEmpty {
                    let textCount = strName.trim.count
                    if UserDefaults.libCurrentLanguage.contains(LIB_ENGLISH_LANGUAGE_CODE),strName.rangeOfCharacter(from: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLKMNOPQRSTUVWXYZ _0123456789-.").inverted) != nil{
                        let invalidNameAlert = UIAlertController(title: FPLocalizationHelper.localize("Invalid_Name"),
                                                                 message: FPLocalizationHelper.localize("msg_plsNoEnterSpecialChars"),
                                                                 preferredStyle: .alert)
                        invalidNameAlert.addAction(UIAlertAction(title: FPLocalizationHelper.localize("OK"), style: .default) { _ in
                            self.showRenamePopup()
                        })
                        invalidNameAlert.applyLegacyActionSheetStyle()
                        self.present(invalidNameAlert, animated: true, completion: nil)
                    }else if textCount > 256{
                        let fileNameTooLongAlert = UIAlertController(title: FPLocalizationHelper.localize("error_dialog_title"),
                                                                     message: FPLocalizationHelper.localize("msg_enterShortfileName"),
                                                                     preferredStyle: .alert)
                        fileNameTooLongAlert.addAction(UIAlertAction(title: FPLocalizationHelper.localize("OK"), style: .default) { _ in
                            self.showRenamePopup()
                        })
                        fileNameTooLongAlert.applyLegacyActionSheetStyle()
                        self.present(fileNameTooLongAlert, animated: true, completion: nil)
                    }else{
                        self.proceedToEditFormName(strName: strName)
                    }
                }else{
                    let invalidNameAlert = UIAlertController(title: FPLocalizationHelper.localize("Invalid_Name"),
                                                             message: FPLocalizationHelper.localize("msg_formNameNotBlank"),
                                                             preferredStyle: .alert)
                    invalidNameAlert.addAction(UIAlertAction(title: FPLocalizationHelper.localize("OK"), style: .default) { _ in
                        self.showRenamePopup()
                    })
                    invalidNameAlert.applyLegacyActionSheetStyle()
                    self.present(invalidNameAlert, animated: true, completion: nil)
                }
            }
        }))
        
        alertController.addAction(.init(title: FPLocalizationHelper.localize("Cancel"), style: .cancel, handler: { action in
            alertController.dismiss(animated: true)
        }))
        alertController.applyLegacyActionSheetStyle()
        self.present(alertController, animated: true)
    }
    
    func proceedToEditFormName(strName:String){
        self.customForm.name = strName
        self.customForm.displayName = strName
        FPFormDataHolder.shared.customForm?.name = strName
        FPFormDataHolder.shared.customForm?.displayName = strName
        self.imgFormTitleEdit.isHidden = true
        self.formNameActivityLoader.isHidden = false
        self.formNameActivityLoader.startAnimating()
        self.btnNext.updateInteraction(isEnabled: false)
        self.btnPrevious.updateInteraction(isEnabled: false)
        self.barSaveButton?.isEnabled = false
        let formExistsLocally = self.customForm.objectId != nil || self.customForm.sqliteId != nil
        if formExistsLocally {
            self.renameForm(name: strName)
        } else {
            self.saveForm()
        }
    }
    
    func cloneCurrentForm() {
        self.isNew = true
        self.isPreviousForm = false
        self.customForm.isAnalysed = false
        
        FPUtility.showHUDWithLoadingMessage()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            
            // Critical QoS Mismatch Fix: Offload heavy form copying to background
            FPFormDataHolder.shared.customForm = self.customForm.getCopyOfCustomForm(isTemplate: false)
            
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                FPUtility.hideHUD()
                self.initializeView()
                self.reloadFormTableSafely()
            }
        }
    }
    
    @objc func cancelButtonAction() {
        // Close keyboard first
        self.view.endEditing(true)
        self.delegate?.mixpanelEvent(eventName: "FORM_CANCEL_CLICKED", properties: nil)
        // Wait briefly for keyboard to dismiss and text fields to commit their values
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            self.performCancelAction()
        }
    }
    
    // The generic "unsaved data would be lost" message doesn't mention that leaving mid-upload
    // also strands the in-progress attachments (they keep uploading in the background, but the
    // form data referencing them gets discarded on dismiss, orphaning them). Surface that
    // explicitly when it's actually true at the moment Cancel is tapped, rather than every time.
    private func fp_cancelConfirmationMessage() -> String {
        let key = fpUploadStatusScope != nil ? "msg_are_sure_upload_in_progress" : "msg_cancel_unsaved_loss"
        return FPLocalizationHelper.localize(key)
    }

    /// Something Cancel would lose: an edited field, or a table with unsaved rows.
    private struct FPUnsavedItem {
        let key: String
        let name: String
        /// Number of unsaved table rows. 0 for other fields, and for a table that only had rows removed.
        let rows: Int
    }

    /// What a field held when the form was opened or last saved.
    private struct FPSavedField {
        let value: String
        let details: String
        let localFiles: Set<String>
    }

    /// Cancel message that lists what was edited and says when the new form itself will be removed.
    /// The upload-in-progress message is kept as is.
    /// - Parameter pending: tables whose autosaved draft rows are not in the form yet.
    private func fp_cancelConfirmationMessage(pending: [FPUnsavedItem], removesForm: Bool) -> String {
        guard fpUploadStatusScope == nil else { return fp_cancelConfirmationMessage() }
        let pendingKeys = Set(pending.map(\.key))
        let items = pending + fp_editedItems().filter { !pendingKeys.contains($0.key) }
        guard !items.isEmpty else {
            // Nothing can be named: no edits, or a change such as a removed file.
            return removesForm
                ? FPLocalizationHelper.localize("msg_cancel_new_form_empty")
                : fp_cancelConfirmationMessage()
        }
        let maxLines = 4
        var lines = [FPLocalizationHelper.localize("msg_cancel_unsaved_header")]
        lines += items.prefix(maxLines).map { item in
            switch item.rows {
            case 0: return String(format: FPLocalizationHelper.localize("msg_cancel_unsaved_item"), item.name)
            // "1 row" has its own key so the text reads in the singular.
            case 1: return String(format: FPLocalizationHelper.localize("msg_cancel_table_rows_item_single"), item.name)
            default: return String(format: FPLocalizationHelper.localize("msg_cancel_table_rows_item"), item.name, item.rows)
            }
        }
        if items.count > maxLines {
            lines.append(String(format: FPLocalizationHelper.localize("msg_cancel_table_rows_more"), items.count - maxLines))
        }
        let loss = removesForm ? "msg_cancel_unsaved_loss_new_form" : "msg_cancel_unsaved_loss"
        return lines.joined(separator: "\n") + "\n\n" + FPLocalizationHelper.localize(loss)
    }

    /// Remembers the current field values as saved. Used only for the text of the Cancel message.
    private func fp_rememberSavedFields() {
        var saved: [String: FPSavedField] = [:]
        fp_forEachEditableField { key, _, field, localFiles in
            saved[key] = FPSavedField(value: field.value ?? "", details: Self.fp_details(of: field), localFiles: localFiles)
        }
        savedFields = saved
    }

    /// Fields that differ from what was last saved, in form order. A field with no saved copy to compare
    /// with (e.g. in a section added since) is left out.
    private func fp_editedItems() -> [FPUnsavedItem] {
        var items: [FPUnsavedItem] = []
        fp_forEachEditableField { key, section, field, localFiles in
            guard let saved = savedFields[key] else { return }
            let value = field.value ?? ""
            let details = Self.fp_details(of: field)
            var isEdited = (details != saved.details && Self.fp_comparable(details) != Self.fp_comparable(saved.details)) || !localFiles.isSubset(of: saved.localFiles)
            var rows = 0
            if value != saved.value {
                let type = field.getUIType()
                if type == .TABLE || type == .TABLE_RESTRICTED {
                    let changes = Self.fp_rowChanges(from: Self.fpFilledTableRows(saved.value), to: Self.fpFilledTableRows(value))
                    rows = changes.edited
                    isEdited = isEdited || rows > 0 || changes.hasRemoved
                } else if FPFormDataHolder.comparableValue(value, uiType: type) != FPFormDataHolder.comparableValue(saved.value, uiType: type),
                          !(saved.value.trim.isEmpty && value == field.defaultValue) {
                    // A new form fills in default values as its fields appear; that is not an edit.
                    isEdited = true
                }
            }
            if isEdited {
                items.append(FPUnsavedItem(key: key, name: Self.fp_itemName(section: section, field: field), rows: rows))
            }
        }
        return items
    }

    private func fp_forEachEditableField(_ body: (_ key: String, _ section: FPSectionDetails, _ field: FPFieldDetails, _ localFiles: Set<String>) -> Void) {
        let files = FPFormDataHolder.shared.getFiledFilesArray()
        for (sectionIndex, section) in FPFormDataHolder.shared.getFormSections().enumerated() {
            for (fieldIndex, field) in section.fields.enumerated() {
                switch field.getUIType() {
                // Auto-populated fields are filled by the app, not by the user.
                case .LABEL, .TABLE_SUMMARY, .HIDDEN, .AUTO_POPULATE: continue
                default: break
                }
                // Only files still on the device: uploaded ones can be loaded or dropped from memory without an edit.
                let localFiles = (files[IndexPath(row: fieldIndex, section: sectionIndex)] ?? [])
                    .filter { ($0.serverUrl ?? "").isEmpty }
                    .compactMap { $0.filePath }
                body(Self.fp_itemKey(section: section, field: field), section, field, Set(localFiles))
            }
        }
    }

    private static func fp_details(of field: FPFieldDetails) -> String {
        guard field.getUIType() == .BUTTON_RADIO else { return "" }
        return (field.attachments ?? "") + "\n" + (field.reasons ?? "")
    }

    /// Saving rewrites the reasons (key order, `id` moved to `reasonTemplateId`) without any edit, so leave those out.
    private static func fp_comparable(_ details: String) -> [String] {
        details.components(separatedBy: "\n").map { part in
            let items = part.getArray()
            guard !items.isEmpty else { return part }
            return fpTableRowsJSON(items.map { $0.filter { $0.key != "id" && $0.key != "reasonTemplateId" } })
        }
    }

    /// How many rows were added or changed, and whether any saved row is gone or changed. Row order is ignored.
    private static func fp_rowChanges(from saved: [[String: Any]], to current: [[String: Any]]) -> (edited: Int, hasRemoved: Bool) {
        var unmatched: [String: Int] = [:]
        for row in saved { unmatched[fpTableRowsJSON([row]), default: 0] += 1 }
        var edited = 0
        for row in current {
            let key = fpTableRowsJSON([row])
            if let count = unmatched[key], count > 0 { unmatched[key] = count - 1 } else { edited += 1 }
        }
        return (edited, unmatched.values.contains { $0 > 0 })
    }

    /// Built from template ids and positions, because local and server ids change when the form is saved.
    private static func fp_itemKey(section: FPSectionDetails, field: FPFieldDetails) -> String {
        [section.templateId ?? section.name, section.sortPosition, field.templateId ?? field.name, field.sortPosition]
            .map { $0 ?? "" }.joined(separator: "|")
    }

    /// "Section – Field", shortened so one long question cannot fill the alert.
    private static func fp_itemName(section: FPSectionDetails, field: FPFieldDetails) -> String {
        let names = [[section.displayName, section.name], [field.displayName, field.name]].compactMap { options -> String? in
            guard let name = options.compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) }).first(where: { !$0.isEmpty }) else { return nil }
            return name.count > 50 ? name.prefix(49) + "…" : name
        }
        return names.joined(separator: " – ")
    }

    /// Finds the tables in `sections` whose draft has filled rows that differ from the table value in the form.
    /// Calls `completion` on the main queue, in form order.
    private func fp_fetchPendingTableDrafts(sections: [FPSectionDetails], completion: @escaping ([FPUnsavedItem]) -> Void) {
        var targets: [(key: String, name: String, sid: Int64?, oid: String?, saved: String)] = []
        for section in sections {
            for field in section.fields {
                let type = field.getUIType()
                guard type == .TABLE || type == .TABLE_RESTRICTED else { continue }
                targets.append((Self.fp_itemKey(section: section, field: field), Self.fp_itemName(section: section, field: field),
                                field.sqliteId?.int64Value, field.objectId?.stringValue, field.value ?? ""))
            }
        }
        guard !targets.isEmpty else { completion([]); return }

        let group = DispatchGroup()
        let lock = NSLock()
        var found: [Int: FPUnsavedItem] = [:]
        for (index, target) in targets.enumerated() {
            group.enter()
            FPTableDraftDatabaseManager().fetchDraftByMultiPath(draftKey: "", fieldLocalId: target.sid, fieldId: target.oid) { draft in
                defer { group.leave() }
                guard let draft, !draft.isEmpty else { return }
                let draftRows = Self.fpFilledTableRows(draft)
                let savedRows = Self.fpFilledTableRows(target.saved)
                guard !draftRows.isEmpty, Self.fpTableRowsJSON(draftRows) != Self.fpTableRowsJSON(savedRows) else { return }
                lock.lock()
                found[index] = FPUnsavedItem(key: target.key, name: target.name, rows: Self.fp_rowChanges(from: savedRows, to: draftRows).edited)
                lock.unlock()
            }
        }
        group.notify(queue: .main) {
            completion(found.keys.sorted().compactMap { found[$0] })
        }
    }

    /// Table rows without local/server ids, leaving out rows where nothing was filled in.
    private static func fpFilledTableRows(_ json: String) -> [[String: Any]] {
        json.getArray().compactMap { row -> [String: Any]? in
            var row = row
            row.removeValue(forKey: "__localId__")
            row.removeValue(forKey: "__id__")
            let filled = row.values.contains { value in
                switch value {
                case let string as String: return !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                case is NSNull: return false
                case let array as [Any]: return !array.isEmpty
                case let dict as [String: Any]: return !dict.isEmpty
                default: return true
                }
            }
            return filled ? row : nil
        }
    }

    private static func fpTableRowsJSON(_ rows: [[String: Any]]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: rows, options: .sortedKeys) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func performCancelAction() {
        if(isNew && !isFromHistory){
            fp_fetchPendingTableDrafts(sections: FPFormDataHolder.shared.getFormSectionsWithHidden()) { [weak self] pending in
                guard let self else { return }
                _ = FPUtility.showAlertController(title: FPLocalizationHelper.localize("msg_cancel_title"), andMessage: self.fp_cancelConfirmationMessage(pending: pending, removesForm: true), completion: nil, withPositiveAction: FPLocalizationHelper.localize("msg_cancel_leave"), style: .default, andHandler: { (action) in
                    if let form = FPFormDataHolder.shared.customForm, let _ = form.sqliteId{
                        FPFormsServiceManager.deleteFormLocally(form: form, ticketId: self.ticketId ?? 0, moduleId: FPFormMduleId) { form, error in
                            DispatchQueue.main.async {
                                AssetFormLinkingDatabaseManager().fetchAndRemoveNotConfirmedAssetLinkingForForm(FPFormDataHolder.shared.customForm)
                                self.fpClearAllTableDrafts()
                                self.dismiss(isRefreshNeeded: true)
                            }
                        }
                    }else{
                        AssetFormLinkingDatabaseManager().fetchAndRemoveNotConfirmedAssetLinkingForForm(FPFormDataHolder.shared.customForm)
                        self.dismiss(isRefreshNeeded: true)
                    }
                }, withNegativeAction: FPLocalizationHelper.localize("msg_cancel_keep_editing"), style: .default, andHandler: nil)
            }
        }else{
            // For existing forms, check if there are unsaved changes
            if FPFormDataHolder.shared.hasFormChanged() {
                // Only sections with a server id lose their drafts on Cancel (fpClearTableDraftsKeepingUnsyncedSections).
                let clearedSections = FPFormDataHolder.shared.getFormSections().filter { $0.objectId != nil }
                fp_fetchPendingTableDrafts(sections: clearedSections) { [weak self] pending in
                    guard let self else { return }
                    // Show alert about unsaved changes
                    _ = FPUtility.showAlertController(
                        title: FPLocalizationHelper.localize("msg_cancel_title"),
                        andMessage: self.fp_cancelConfirmationMessage(pending: pending, removesForm: false),
                        completion: nil,
                        withPositiveAction: FPLocalizationHelper.localize("msg_cancel_leave"),
                        style: .default,
                        andHandler: { (action) in
                            AssetFormLinkingDatabaseManager().fetchAndRemoveNotConfirmedAssetLinkingForForm(FPFormDataHolder.shared.customForm)
                            self.fpClearTableDraftsKeepingUnsyncedSections()
                            self.closeWithoutSaving()
                        },
                        withNegativeAction: FPLocalizationHelper.localize("msg_cancel_keep_editing"),
                        style: .default,
                        andHandler: nil
                    )
                }
            } else {
                // No changes detected - dismiss directly without alert or refresh
                AssetFormLinkingDatabaseManager().fetchAndRemoveNotConfirmedAssetLinkingForForm(FPFormDataHolder.shared.customForm)
                // Table drafts are kept here on purpose: hasFormChanged() ignores drafts, so a form reloaded
                // from the server (empty table) looks unchanged even when an unsaved draft holds the user's rows.
                // They are cleared by a confirmed discard, a save, or logout; the table editor still offers Restore.
                self.closeWithoutSaving()
            }
        }
    }
    
    
    /// Closes an existing form without saving. Sections saved with Next/Previous or added earlier are already in the
    /// local DB, but the list still holds the form as it was when opened, and would reopen that old copy. So reload
    /// the list first, in the same order as a normal save.
    func closeWithoutSaving() {
        guard mayHaveSavedSections, let delegate else {
            dismiss(isRefreshNeeded: false)
            return
        }
        delegate.formUpdated(completion: { [weak self] in
            self?.dismiss()
        })
    }

    func dismiss(isRefreshNeeded:Bool = false)  {
        stopLoadings()
        // resignFirstResponder() on the controller leaves the focused field's keyboard up; UIKit then
        // re-shows it against the dismissed hierarchy ("no common ancestor" crash), so end editing on the view.
        self.view.endEditing(true)
        // Clear session ID immediately when dismissing
        FPFormDataHolder.shared.currentFormSessionId = ""
        DispatchQueue.main.asyncAfter(
            deadline:.now()+0.2,
            execute: {
                FPFormDataHolder.shared.reset()
            })
        if isNew{
            self.delegate?.newFormCancelClicked()
        }
        self.navigationController?.dismiss(animated: true) {
            if isRefreshNeeded{
                self.delegate?.formUpdated(completion: nil)
            }
        }
    }
    
    func validateToSave() -> Bool {
        if let formCF = FPFormDataHolder.shared.customForm {
            for item in formCF.sections ?? [] {
                for fieldItem in item.fields {
                    if fieldItem.mandatory, fieldItem.needToCheckMandatoryFlag(), (fieldItem.value == nil || fieldItem.value?.isEmpty ?? false) {
                        _  = FPUtility.showAlertController(title: FPLocalizationHelper.localize("lbl_Data_required"), message: "\(fieldItem.displayName ?? "")", completion: nil)
                        return false
                    }else if fieldItem.getUIType() == .BUTTON_RADIO{
                       // if fieldItem.mandatory,
                         if let value = fieldItem.value?.lowercased(), fieldItem.openDeficencySelectedOption(value: value) == true, let reasnDict = fieldItem.reasons?.getArray().first as? [String:Any] {
                            if reasnDict["description"] == nil || (reasnDict["description"] as? String)?.isEmpty == true{
                                _  = FPUtility.showAlertController(title: FPLocalizationHelper.localize("error_dialog_title"), message: FPLocalizationHelper.localize("msg_select_reasons_all_deficiencies"), completion: nil)
                                return false
                            }
                        }
                    }
                }
            }
        }
        return true
    }

    private func fpClearAllTableDrafts(formLocalId override: String? = nil) {
        let tid = self.ticketId?.stringValue ?? "0"
        let fid = override
                  ?? FPFormDataHolder.shared.customForm?.sqliteId?.stringValue
                  ?? FPFormDataHolder.shared.customForm?.localClientId
                  ?? "0"
        FPTableDraftDatabaseManager().deleteAllDraftsForForm(ticketId: tid, formLocalId: fid)
    }

    /// Cancel on an existing form: drop drafts of sections the server already has, but keep the drafts of a
    /// duplicated/scanned section that was never saved (no server id). Its rows may exist only as a draft, and
    /// the restore prompt in the table editor is the only way to get them back.
    private func fpClearTableDraftsKeepingUnsyncedSections() {
        for section in FPFormDataHolder.shared.getFormSections() where section.objectId != nil {
            fpClearTableDraftsForSection(section)
        }
    }

    /// Deletes a table draft only when it equals the table value that is saved in the holder. A draft that differs holds
    /// rows that never reached the form, so it is kept and the table editor offers Restore. Call before the holder is
    /// replaced, while it still holds what was just saved.
    private func fpClearRedundantTableDrafts() {
        var targets: [(sid: Int64?, oid: String?, saved: String)] = []
        for section in FPFormDataHolder.shared.getFormSectionsWithHidden() {
            for field in section.fields {
                let type = field.getUIType()
                guard type == .TABLE || type == .TABLE_RESTRICTED else { continue }
                targets.append((field.sqliteId?.int64Value, field.objectId?.stringValue, field.value ?? ""))
            }
        }
        guard !targets.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            for target in targets {
                FPTableDraftDatabaseManager().fetchDraftByMultiPath(draftKey: "", fieldLocalId: target.sid, fieldId: target.oid) { draft in
                    guard let draft = draft, !draft.isEmpty else { return }
                    if Self.fpNormalizedTableJSON(draft) == Self.fpNormalizedTableJSON(target.saved) {
                        FPTableDraftDatabaseManager().deleteDraftsForField(fieldLocalId: target.sid, fieldId: target.oid)
                    }
                }
            }
        }
    }

    /// Table rows compared without the ids that are assigned locally or by the server.
    private static func fpNormalizedTableJSON(_ json: String) -> String {
        let rows = json.getArray().map { row -> [String: Any] in
            var row = row
            row.removeValue(forKey: "__localId__")
            row.removeValue(forKey: "__id__")
            return row
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rows, options: .sortedKeys),
              let normalized = String(data: data, encoding: .utf8) else { return json }
        return normalized
    }

    private func fpClearTableDraftsForSection(_ section: FPSectionDetails) {
        let tableFields = section.fields.filter {
            let t = $0.getUIType()
            return t == .TABLE || t == .TABLE_RESTRICTED
        }
        guard !tableFields.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            for field in tableFields {
                let sid = field.sqliteId?.int64Value
                let oid = field.objectId?.stringValue
                FPTableDraftDatabaseManager().deleteDraftsForField(fieldLocalId: sid, fieldId: oid)
            }
        }
    }
}

// MARK: - Poor Network Helpers

extension FPFormViewController{

    // Shared by every pending/count/fallback-name check below so regular "Section Attachment"
    // fields and table-cell attachments are always judged the same way.
    private func fp_isPendingMedia(_ media: SSMedia) -> Bool {
        media.filePath?.isEmpty == false && (media.serverUrl ?? "").isEmpty
    }

    private func fp_tableMedia(for scope: FPUploadStatusScope) -> [SSMedia] {
        switch scope {
        case .all:
            return FPFormDataHolder.shared.tableMedia.flatMap { $0.mediaAdded }
        case .section(let sectionIndex):
            return FPFormDataHolder.shared.tableMedia
                .filter { $0.parentTableIndex?.section == sectionIndex }
                .flatMap { $0.mediaAdded }
        }
    }

    private func hasPendingMediaUploads() -> Bool {
        if FPFormDataHolder.shared.getFiledFilesArray()
            .values.contains(where: { $0.contains(where: fp_isPendingMedia) }) {
            return true
        }
        return fp_tableMedia(for: .all).contains(where: fp_isPendingMedia)
    }

    private func hasPendingMediaUploadsForSection(_ section: Int) -> Bool {
        if FPFormDataHolder.shared.getFiledFilesArrayForSection(section: section)
            .values.contains(where: { $0.contains(where: fp_isPendingMedia) }) {
            return true
        }
        return fp_tableMedia(for: .section(section)).contains(where: fp_isPendingMedia)
    }
    
    private func showPoorNetworkAlert(diagnostic: FPUtility.FPNetworkQualityDiagnostic?, continueAction: @escaping () -> Void) {
        var message = FPLocalizationHelper.localize("poor_network_message")
        if let diagnostic {
            message += "\n\n" + diagnostic.detailText
        }
        let alert = UIAlertController(
            title: FPLocalizationHelper.localize("poor_network_title"),
            message: message,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: FPLocalizationHelper.localize("poor_network_action_continue"), style: .default) { _ in
            continueAction()
        })
        alert.addAction(UIAlertAction(title: FPLocalizationHelper.localize("Cancel"), style: .cancel) { [weak self] _ in
            self?.stopLoadings()
        })
        present(alert, animated: true)
    }

    private func fp_setupUploadStatusStrip() {
        guard fpUploadStatusContainer == nil else { return }

        // `container` only hosts the drop shadow (masksToBounds must stay off for a shadow to
        // render); `contentView` carries the corner radius + opaque background and clips its
        // children. A blurred background here let scrolled-past content show through messily —
        // a solid card reads far cleaner and matches the reference design.
        // Sizes pulled from the reference design's rendered DOM (rgb(245,248,255) background,
        // 30pt icon circle, 13.5/11.5/15pt type) rather than approximated.
        let designBlue = Self.fpUploadDesignBlue

        let container = UIView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.backgroundColor = .clear
        container.alpha = 0
        container.isHidden = true

        // No corner radius: the reference design's strip is a plain square-edged bar — the
        // rounded look in the design mock's screenshots came from the phone bezel around it,
        // not the strip itself.
        let contentView = UIView()
        contentView.translatesAutoresizingMaskIntoConstraints = false
        contentView.backgroundColor = UIColor(red: 245/255, green: 248/255, blue: 255/255, alpha: 1)
        contentView.layer.masksToBounds = true

        let bottomHairline = UIView()
        bottomHairline.translatesAutoresizingMaskIntoConstraints = false
        bottomHairline.backgroundColor = designBlue.withAlphaComponent(0.1)

        // Sits around the icon circle, slightly larger in diameter, and only spins while an
        // upload is actively in flight (the arrow's own bob/launch animation keeps running at
        // the same time) — a ring "orbiting" the icon reads more clearly as active progress than
        // the arrow motion alone.
        let iconRing = ZTSpinner()
        iconRing.translatesAutoresizingMaskIntoConstraints = false
        iconRing.color = designBlue
        // ZTSpinner now defaults to animating — this one only spins while an upload is
        // actually in flight (started explicitly elsewhere), so stop it right away.
        iconRing.stopAnimating()

        let iconContainer = UIView()
        iconContainer.translatesAutoresizingMaskIntoConstraints = false
        iconContainer.backgroundColor = UIColor.white
        iconContainer.layer.cornerRadius = 13
        iconContainer.layer.borderWidth = 1
        iconContainer.layer.borderColor = designBlue.withAlphaComponent(0.12).cgColor

        let iconView = UIImageView(image: UIImage(systemName: "arrow.up"))
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.contentMode = .scaleAspectFit
        iconView.tintColor = designBlue

        let spinner = ZTSpinner()
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.color = designBlue
        // Same reasoning as iconRing above — defaults to animating now, but this one
        // should stay off until an upload is actually in flight.
        spinner.stopAnimating()

        let titleLabel = UILabel()
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = UIFont.systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = Self.fpUploadDesignInk
        titleLabel.numberOfLines = 1
        titleLabel.text = ""

        // Subtitle is built from three runs ("X of Y" in gray, a gray "·", the filename in ink)
        // rather than one label, matching the reference design's per-segment coloring.
        let subtitleLabel = UILabel()
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.font = UIFont.systemFont(ofSize: 11.5, weight: .regular)
        subtitleLabel.numberOfLines = 1
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.text = ""

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.axis = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3

        let percentageLabel = UILabel()
        percentageLabel.translatesAutoresizingMaskIntoConstraints = false
        percentageLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        percentageLabel.textColor = designBlue
        percentageLabel.textAlignment = .right
        percentageLabel.text = ""
        percentageLabel.setContentHuggingPriority(.required, for: .horizontal)
        percentageLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let progressView = UIProgressView(progressViewStyle: .bar)
        progressView.translatesAutoresizingMaskIntoConstraints = false
        progressView.trackTintColor = UIColor.systemGray6
        progressView.progressTintColor = designBlue
        progressView.progress = 0
        progressView.clipsToBounds = true

        container.addSubview(contentView)
        contentView.addSubview(progressView)
        contentView.addSubview(iconRing)
        contentView.addSubview(iconContainer)
        iconContainer.addSubview(iconView)
        iconContainer.addSubview(spinner)
        contentView.addSubview(textStack)
        contentView.addSubview(percentageLabel)
        contentView.addSubview(bottomHairline)
        view.addSubview(container)

        let bottomConstraint = container.bottomAnchor.constraint(equalTo: viewBottom.topAnchor, constant: 0)
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomConstraint,
            container.heightAnchor.constraint(equalToConstant: 51),

            contentView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            contentView.topAnchor.constraint(equalTo: container.topAnchor),
            contentView.bottomAnchor.constraint(equalTo: container.bottomAnchor),

            progressView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            progressView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            progressView.topAnchor.constraint(equalTo: contentView.topAnchor),
            progressView.heightAnchor.constraint(equalToConstant: 2),

            bottomHairline.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            bottomHairline.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            bottomHairline.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            bottomHairline.heightAnchor.constraint(equalToConstant: 1),

            iconContainer.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14),
            iconContainer.widthAnchor.constraint(equalToConstant: 26),
            iconContainer.heightAnchor.constraint(equalToConstant: 26),
            iconContainer.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),

            iconRing.centerXAnchor.constraint(equalTo: iconContainer.centerXAnchor),
            iconRing.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),
            iconRing.widthAnchor.constraint(equalTo: iconContainer.widthAnchor, constant: 4),
            iconRing.heightAnchor.constraint(equalTo: iconContainer.heightAnchor, constant: 4),

            iconView.centerXAnchor.constraint(equalTo: iconContainer.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            spinner.centerXAnchor.constraint(equalTo: iconContainer.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 14),
            spinner.heightAnchor.constraint(equalToConstant: 14),

            textStack.leadingAnchor.constraint(equalTo: iconContainer.trailingAnchor, constant: 11),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: percentageLabel.leadingAnchor, constant: -10),
            textStack.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),

            percentageLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -14),
            percentageLabel.centerYAnchor.constraint(equalTo: textStack.centerYAnchor)
        ])

        fpUploadStatusContainer = container
        fpUploadStatusTitleLabel = titleLabel
        fpUploadStatusSubtitleLabel = subtitleLabel
        fpUploadStatusPercentageLabel = percentageLabel
        fpUploadStatusArrowIconView = iconView
        fpUploadStatusSpinner = spinner
        fpUploadStatusIconRing = iconRing
        fpUploadStatusProgressView = progressView
        fpUploadStatusBottomConstraint = bottomConstraint
    }

    // Counts regular "Section Attachment" fields AND table-cell attachments together, so a
    // section that has both kinds shows one combined total/progress instead of the strip only
    // ever reflecting the regular fields.
    private func fp_pendingUploadCount(for scope: FPUploadStatusScope) -> Int {
        let uploadsByField: [IndexPath: [SSMedia]]
        switch scope {
        case .all:
            uploadsByField = FPFormDataHolder.shared.getFiledFilesArray()
        case .section(let sectionIndex):
            uploadsByField = FPFormDataHolder.shared.getFiledFilesArrayForSection(section: sectionIndex)
        }
        let fieldCount = uploadsByField.values.reduce(0) { total, items in
            total + items.filter(fp_isPendingMedia).count
        }
        let tableCount = fp_tableMedia(for: scope).filter(fp_isPendingMedia).count
        return fieldCount + tableCount
    }

    private func fp_fallbackCurrentUploadingFileName(for scope: FPUploadStatusScope) -> String? {
        let uploadsByField: [IndexPath: [SSMedia]]
        switch scope {
        case .all:
            uploadsByField = FPFormDataHolder.shared.getFiledFilesArray()
        case .section(let sectionIndex):
            uploadsByField = FPFormDataHolder.shared.getFiledFilesArrayForSection(section: sectionIndex)
        }
        let allPending = uploadsByField.values.flatMap { $0 } + fp_tableMedia(for: scope)
        if let media = allPending.first(where: fp_isPendingMedia) {
            let name = media.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                return name
            }
            if let filePath = media.filePath, !filePath.isEmpty {
                return URL(fileURLWithPath: filePath).lastPathComponent
            }
        }
        return nil
    }

    @objc private func fp_attachmentUploadDidStart(_ notification: Notification) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.fp_attachmentUploadDidStart(notification)
            }
            return
        }

        guard let fileName = notification.userInfo?["fileName"] as? String else { return }
        let normalized = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }

        let current = fpActiveUploadNames[normalized] ?? 0
        fpActiveUploadNames[normalized] = current + 1
        if current == 0 {
            fpActiveUploadOrder.append(normalized)
        }
        fp_updateUploadStatusProgressUI()
    }

    @objc private func fp_attachmentUploadDidFinish(_ notification: Notification) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.fp_attachmentUploadDidFinish(notification)
            }
            return
        }

        guard let fileName = notification.userInfo?["fileName"] as? String else { return }
        let normalized = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }

        if let current = fpActiveUploadNames[normalized], current > 1 {
            fpActiveUploadNames[normalized] = current - 1
        } else {
            fpActiveUploadNames[normalized] = nil
            fpActiveUploadOrder.removeAll { $0 == normalized }
        }
        fp_updateUploadStatusProgressUI()
    }

    private func fp_updateUploadStatusProgressUI() {
        guard let scope = fpUploadStatusScope, fpUploadStatusTotalCount > 0 else {
            return
        }
        // Late upload notifications or a timer tick must not bring the strip back after the save has ended.
        guard isSaveRefreshing else {
            fp_hideUploadStatusStrip(animated: false)
            return
        }
        let pending = fp_pendingUploadCount(for: scope)
        if pending <= 0 {
            fp_hideUploadStatusStrip()
            return
        }

        let completed = max(0, min(fpUploadStatusTotalCount, fpUploadStatusTotalCount - pending))

        // Compression runs sequentially before the first network upload fires, so nothing has
        // completed and nothing is actively in-flight yet. Without this, the strip sits showing
        // "0 of N / 0%" for the whole compression stretch and looks frozen.
        if completed == 0 && fpActiveUploadNames.isEmpty {
            fp_showPreparingStatusStrip()
            return
        }

        let progress = Float(completed) / Float(fpUploadStatusTotalCount)
        let title = FPLocalizationHelper.localize("upload_status_uploading_attachments")

        let countText = FPLocalizationHelper.localizeWith(
            args: ["\(completed)", "\(fpUploadStatusTotalCount)"],
            key: "upload_status_files_uploaded_format"
        )
        let subtitle = NSMutableAttributedString(
            string: countText,
            attributes: [.foregroundColor: Self.fpUploadDesignGray]
        )
        if let currentFile = fpActiveUploadOrder.first ?? fp_fallbackCurrentUploadingFileName(for: scope) {
            subtitle.append(NSAttributedString(string: " · ", attributes: [.foregroundColor: Self.fpUploadDesignGray]))
            subtitle.append(NSAttributedString(string: currentFile, attributes: [.foregroundColor: Self.fpUploadDesignInk]))
        }

        let percentage = "\(Int(round(progress * 100)))%"

        fp_showUploadStatusStrip(
            title: title,
            subtitle: subtitle,
            percentage: percentage,
            progress: progress,
            animated: false
        )
    }

    private func fp_startUploadStatusTracking(scope: FPUploadStatusScope) {
        // Offline saves never reach compressAndUploadMedia (it short-circuits into
        // offline-support storage), so no start/finish notifications ever fire and
        // the strip would sit frozen at "0 of N / 0%" until it's dismissed. Only
        // track real network uploads.
        guard FPUtility.isConnectedToNetwork() else {
            fp_hideUploadStatusStrip()
            return
        }
        let total = fp_pendingUploadCount(for: scope)
        guard total > 0 else {
            fp_hideUploadStatusStrip()
            return
        }

        fpUploadStatusScope = scope
        fpUploadStatusTotalCount = total
        fpActiveUploadNames.removeAll()
        fpActiveUploadOrder.removeAll()
        fpUploadStatusTimer?.invalidate()
        fp_updateUploadStatusProgressUI()

        fpUploadStatusTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.fp_updateUploadStatusProgressUI()
        }
        RunLoop.main.add(fpUploadStatusTimer!, forMode: .common)
    }

    private func fp_startUploadArrowAnimation() {
        fpUploadStatusIconRing?.startAnimating()
        guard let arrowLayer = fpUploadStatusArrowIconView?.layer else { return }
        // Reads as the arrow launching upward and fading out, then instantly resetting below to
        // launch again — a much more legible "actively uploading" cue than a small symmetric bob.
        if arrowLayer.animation(forKey: "fp.upload.arrow.launch") == nil {
            let launch = CAKeyframeAnimation(keyPath: "transform.translation.y")
            launch.values = [4, -8]
            launch.keyTimes = [0, 1]
            launch.duration = 1.2
            launch.repeatCount = .infinity
            launch.timingFunction = CAMediaTimingFunction(name: .easeOut)
            arrowLayer.add(launch, forKey: "fp.upload.arrow.launch")
        }
        if arrowLayer.animation(forKey: "fp.upload.arrow.fade") == nil {
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [1.0, 1.0, 0.0, 0.0]
            fade.keyTimes = [0, 0.55, 0.85, 1.0]
            fade.duration = 1.2
            fade.repeatCount = .infinity
            fade.calculationMode = .linear
            arrowLayer.add(fade, forKey: "fp.upload.arrow.fade")
        }
    }

    private func fp_stopUploadArrowAnimation() {
        fpUploadStatusIconRing?.stopAnimating()
        fpUploadStatusArrowIconView?.layer.removeAnimation(forKey: "fp.upload.arrow.launch")
        fpUploadStatusArrowIconView?.layer.removeAnimation(forKey: "fp.upload.arrow.fade")
    }

    // btnQuickNote floats in the same bottom-trailing area the full-width strip now occupies.
    // Deliberately no "was visible before" flag to save/restore — that can only be right if
    // every hide is paired with exactly one matching restore, and one missed call (an early
    // return, a guard, a path we didn't think of) leaves it hidden forever. Instead this is
    // recomputed fresh from ground truth every time: eligible-to-show state (isEnableQuickNotes /
    // isAnalysed / isFromHistory) combined with whether the strip actually currently occupies the
    // screen. Call this any time either input could have changed.
    private func fp_quickNoteEligibleForDisplay() -> Bool {
        isEnableQuickNotes && !(isAnalysed || isFromHistory)
    }

    private func fp_updateQuickNoteVisibility() {
        guard let btnQuickNote else { return }
        btnQuickNote.isHidden = !fp_quickNoteEligibleForDisplay() || fpUploadStatusIsCurrentlyVisible
    }

    private func fp_cancelPendingHideAnimation() {
        fpUploadStatusPendingHideWork?.cancel()
        fpUploadStatusPendingHideWork = nil
    }

    private var fpUploadStatusIsCurrentlyVisible: Bool {
        fpUploadStatusContainer?.isHidden == false && (fpUploadStatusContainer?.alpha ?? 0) > 0
    }

    private func fp_showUploadStatusStrip(title: String, subtitle: NSAttributedString, percentage: String, progress: Float? = nil, animated: Bool = true) {
        DispatchQueue.main.async {
            self.fp_cancelPendingHideAnimation()

            // Once the strip is already on screen, swapping its text/icon is a content update —
            // crossfade it instead of popping instantly, which is what read as a "blink" on every
            // 0.4s tick and every start/finish notification.
            let wasAlreadyVisible = self.fpUploadStatusIsCurrentlyVisible
            let applyContent: () -> Void = {
                self.fpUploadStatusTitleLabel?.text = title
                self.fpUploadStatusSubtitleLabel?.attributedText = subtitle
                self.fpUploadStatusPercentageLabel?.text = percentage
                self.fpUploadStatusSpinner?.stopAnimating()
                self.fpUploadStatusArrowIconView?.isHidden = false
            }
            if wasAlreadyVisible, let container = self.fpUploadStatusContainer {
                UIView.transition(with: container, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction], animations: applyContent)
            } else {
                applyContent()
            }

            if let progress {
                self.fpUploadStatusProgressView?.setProgress(progress, animated: true)
            }
            self.fp_startUploadArrowAnimation()
            self.fpUploadStatusBottomConstraint?.constant = 0
            self.fpUploadStatusContainer?.isHidden = false
            self.fp_updateQuickNoteVisibility()

            guard !wasAlreadyVisible else {
                self.view.layoutIfNeeded()
                return
            }

            self.fpUploadStatusContainer?.transform = CGAffineTransform(translationX: 0, y: 6)
            let applyVisible: () -> Void = {
                self.fpUploadStatusContainer?.alpha = 1
                self.fpUploadStatusContainer?.transform = .identity
                self.view.layoutIfNeeded()
            }
            if animated {
                UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut, .beginFromCurrentState], animations: applyVisible)
            } else {
                applyVisible()
            }
        }
    }

    // Shown while compression is still running for every pending item — before the first
    // network upload has started, so there's no meaningful count or percentage yet.
    private func fp_showPreparingStatusStrip() {
        DispatchQueue.main.async {
            self.fp_cancelPendingHideAnimation()

            let wasAlreadyVisible = self.fpUploadStatusIsCurrentlyVisible
            let applyContent: () -> Void = {
                self.fpUploadStatusTitleLabel?.text = FPLocalizationHelper.localize("upload_status_preparing_attachments")
                self.fpUploadStatusSubtitleLabel?.text = ""
                self.fpUploadStatusPercentageLabel?.text = ""
                self.fp_stopUploadArrowAnimation()
                self.fpUploadStatusArrowIconView?.isHidden = true
                self.fpUploadStatusSpinner?.startAnimating()
            }
            if wasAlreadyVisible, let container = self.fpUploadStatusContainer {
                UIView.transition(with: container, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction], animations: applyContent)
            } else {
                applyContent()
            }

            self.fpUploadStatusProgressView?.setProgress(0, animated: false)
            self.fpUploadStatusBottomConstraint?.constant = 0
            self.fpUploadStatusContainer?.isHidden = false
            self.fp_updateQuickNoteVisibility()

            guard !wasAlreadyVisible else {
                self.view.layoutIfNeeded()
                return
            }

            self.fpUploadStatusContainer?.transform = CGAffineTransform(translationX: 0, y: 6)
            UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut, .beginFromCurrentState], animations: {
                self.fpUploadStatusContainer?.alpha = 1
                self.fpUploadStatusContainer?.transform = .identity
                self.view.layoutIfNeeded()
            })
        }
    }

    private func fp_hideUploadStatusStrip(animated: Bool = true) {
        DispatchQueue.main.async {
            self.fpUploadStatusTimer?.invalidate()
            self.fpUploadStatusTimer = nil
            self.fpUploadStatusScope = nil
            self.fpUploadStatusTotalCount = 0
            self.fpActiveUploadNames.removeAll()
            self.fpActiveUploadOrder.removeAll()

            let performHide: () -> Void = {
                let applyHidden: () -> Void = {
                    self.fpUploadStatusContainer?.alpha = 0
                    self.fpUploadStatusContainer?.transform = CGAffineTransform(translationX: 0, y: 4)
                }
                let completion: (Bool) -> Void = { finished in
                    // UIKit still invokes this (with finished == false) if a later show call
                    // interrupts this animation by animating the same properties again — e.g. the
                    // next section's upload starting while this strip is still fading out. In
                    // that case the interrupting show has already applied its own state (new
                    // text, container visible again); blindly wiping everything back to the
                    // "hidden" end-state here would stomp on it and flash the strip out again
                    // right after it reappeared. Only apply the hidden end-state when this
                    // animation actually ran to completion on its own.
                    guard finished else { return }
                    self.fpUploadStatusSpinner?.stopAnimating()
                    self.fp_stopUploadArrowAnimation()
                    self.fpUploadStatusArrowIconView?.isHidden = false
                    self.fpUploadStatusTitleLabel?.text = ""
                    self.fpUploadStatusSubtitleLabel?.text = ""
                    self.fpUploadStatusPercentageLabel?.text = ""
                    self.fpUploadStatusProgressView?.progress = 0
                    self.fpUploadStatusContainer?.isHidden = true
                    self.fpUploadStatusContainer?.transform = .identity
                    // Only now has the strip actually left the screen — safe to bring
                    // btnQuickNote back without the two ever overlapping.
                    self.fp_updateQuickNoteVisibility()
                }
                UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseIn, .beginFromCurrentState], animations: applyHidden, completion: completion)
            }

            guard animated else {
                self.fp_cancelPendingHideAnimation()
                self.fpUploadStatusContainer?.alpha = 0
                self.fpUploadStatusContainer?.transform = .identity
                self.fpUploadStatusSpinner?.stopAnimating()
                self.fp_stopUploadArrowAnimation()
                self.fpUploadStatusArrowIconView?.isHidden = false
                self.fpUploadStatusTitleLabel?.text = ""
                self.fpUploadStatusSubtitleLabel?.text = ""
                self.fpUploadStatusPercentageLabel?.text = ""
                self.fpUploadStatusProgressView?.progress = 0
                self.fpUploadStatusContainer?.isHidden = true
                self.fp_updateQuickNoteVisibility()
                return
            }

            // A hide immediately followed by another show — e.g. the tracker re-arming for the
            // next section, or a stale timer tick landing right after the last file finished —
            // would otherwise flash the strip fully out and back in. Give an imminent show a
            // brief window to cancel this before anything actually animates.
            self.fp_cancelPendingHideAnimation()
            let work = DispatchWorkItem(block: performHide)
            self.fpUploadStatusPendingHideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
        }
    }

    private func fp_showAttachmentUploadStatusIfNeeded(_ shouldShow: Bool, scope: FPUploadStatusScope) {
        if shouldShow {
            fp_startUploadStatusTracking(scope: scope)
        } else {
            fp_hideUploadStatusStrip()
        }
    }

}


//MARK: Text Field delegate
extension FPFormViewController: UITextFieldDelegate{
    func textFieldShouldBeginEditing(_ textField: UITextField) -> Bool {
        if textField == txtFieldSection{
            self.pickedSection = nil
            self.previousSection = self.section
            pickerView?.selectRow(self.section, inComponent: 0, animated: true)
            self.btnNext.updateInteraction(isEnabled: false)
            self.btnPrevious.updateInteraction(isEnabled: false)
        }
        return true
    }
    func textFieldShouldEndEditing(_ textField: UITextField) -> Bool {
        if textField == txtFieldSection{
            self.btnNext.updateInteraction(isEnabled: true)
            self.btnPrevious.updateInteraction(isEnabled: true)
        }
        return true
    }
}

extension FPFormViewController: UITableViewDataSource,UITableViewDelegate{
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return FPFormDataHolder.shared.getFieldsCountFor(section: self.section)
    }
    
    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let sectionItem = FPFormDataHolder.shared.getRowForSection(self.section, at: indexPath.row) else{return UITableViewCell()}
        switch(sectionItem.getUIType()){
        case .CHART:
            return getChartCellFor(tableView: tableView, sectionItem, indexPath)
        case .LABEL:
            return getLabelCellFor(tableView: tableView, sectionItem, indexPath)
        case .INPUT,.AUTO_POPULATE,.TEXTAREA, .SCANNER: //, .DROPDOWN
            return getTextCellFor(tableView: tableView, sectionItem, indexPath)
        case .DROPDOWN:
            return getDropDownCellFor(tableView: tableView, sectionItem, indexPath)
        case .RADIO, .CHECKBOX:
            return getRadioCellFor(tableView: tableView, sectionItem, indexPath)
        case .TABLE, .TABLE_RESTRICTED:
            return getTableCellFor(tableView: tableView, sectionItem, indexPath)
        case .BUTTON_RADIO:
            return getRadioButtonCellFor(tableView: tableView, sectionItem, indexPath)
        case .FILE:
            return getFileCell(tableView: tableView, sectionItem, indexPath)
        case .SIGNATURE_PAD:
            return getSignatureCellFor(tableView: tableView, sectionItem, indexPath)
        default:
            return UITableViewCell()
            
        }
    }
    
    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        if let cell = cell as? FPTableCollectionViewCell {
            // Configuring the cell already marked the preview for a redraw, so draw it once here.
            // Do not reload it again: that builds every preview cell a second time.
            cell.setNeedsLayout()
            cell.layoutIfNeeded()
        }
    }
    
    func tableView(_ tableView: UITableView, estimatedHeightForRowAt indexPath: IndexPath) -> CGFloat {
        // Provide estimated height to help table view calculate cell positions correctly
        // This prevents cells from being configured with incorrect bounds
        guard let sectionItem = FPFormDataHolder.shared.getRowForSection(self.section, at: indexPath.row) else{
            return 200 // Default estimated height
        }
        
        // Return a reasonable estimate based on field type
        if sectionItem.getUIType() == .TABLE {
            return 300 // Tables typically need more height
        }
        return 200 // Default for other field types
    }
    
    fileprivate func fileItemDidTapped(_ selectedIndex: Int, _ indexPath: IndexPath) {
        let files = FPFormDataHolder.shared.getFiledFilesArrayForSection(section: indexPath.section)[indexPath] ?? []
        FPMedia.presentAttachmentGallery(files, selectedIndex: selectedIndex, from: self)
    }

    //MARK: get file cell
    fileprivate func getFileCell(tableView: UITableView, _ sectionItem: FPFieldDetails, _ indexPath: IndexPath)-> UITableViewCell {
        
        if let cell = tableView.dequeueReusableCell(withIdentifier: FILE_CELL) as? FPFileInputTableViewCell {
            let fileIndexPath =  IndexPath(row: indexPath.row, section: self.section)
            if let value = sectionItem.value?.getArray(), !(isFileAttachedInIndex[fileIndexPath] ?? false) {
                isFileAttachedInIndex[fileIndexPath] = true
                value.forEach { uploadedItem in
                    if let name = uploadedItem["altText"] as? String, let id = uploadedItem["id"] as? String {
                        let media  = SSMedia(name: name, id: self.isPreviousForm ? "": id, mimeType: (uploadedItem["file"] as? String)?.fileMimeType(), serverUrl: uploadedItem["file"] as? String, moduleType: .forms)
                        FPFormDataHolder.shared.addFileAt(index:fileIndexPath, withMedia: media)
                    }
                }
            }
            
            if sectionItem.mandatory{
                let fontAttributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 17, weight: .semibold), .foregroundColor: UIColor.black]
                let baseString =  NSAttributedString(string: " \(sectionItem.displayName ?? "")", attributes: fontAttributes)
                let attributes: [NSAttributedString.Key: Any] = [.foregroundColor: UIColor.red]
                let starString =  NSAttributedString(string: "*", attributes: attributes)
                let mutableString = NSMutableAttributedString(attributedString: starString)
                mutableString.append(baseString)
                cell.lblQuestion.attributedText = mutableString
            }else{
                cell.lblQuestion.text = sectionItem.displayName
                cell.lblQuestion.font = UIFont.systemFont(ofSize: 17, weight: .semibold)
                cell.lblQuestion.textColor = .black
            }
            cell.indexPath = fileIndexPath
            cell.delegate = self
            cell.tagListView.enableRemoveButton = !self.isViewOnlyForm
            cell.btnAttachFile.isHidden = self.isViewOnlyForm
            cell.configureCell(files: FPFormDataHolder.shared.getFiledFilesArrayForSection(section: self.section)[fileIndexPath])
            // [weak self]: the cell is owned by formTableView (owned by this VC); a strong capture is a cycle.
            cell.onItemsRemoved = { [weak self] index in
                guard let self = self else { return }
                if !self.isViewOnlyForm{
                    if let media = FPFormDataHolder.shared.getFiledFilesArrayForSection(section: self.section)[fileIndexPath]?[index], FPUtility.isConnectedToNetwork() ||  media.id == nil  {
                        FPFormDataHolder.shared.removeMediaAt(indexPath: fileIndexPath, index: index)
                        self.formTableView.reloadData()
                    } else {
                        _  = FPUtility.showAlertController(title:FPLocalizationHelper.localize("alert_dialog_title"), message:
                                                            FPLocalizationHelper.localize("msg_can_not_delete_attachment_offline")){}
                    }
                }
                
            }
            cell.onItemsClicked = { [weak self] index in
                self?.fileItemDidTapped(index, fileIndexPath)
            }
            return cell
        }
        return UITableViewCell()
    }
    
    fileprivate func ngetFileCell(tableView: UITableView, _ sectionItem: FPFieldDetails, _ indexPath: IndexPath)-> UITableViewCell {
        
        let cell = tableView.dequeueReusableCell(withIdentifier: "FPFileAttachmentFieldCell")
        cell?.backgroundColor = .clear
        cell?.selectionStyle = .none
        
        let fileIndexPath =  IndexPath(row: indexPath.row, section: self.section)
        if let value = sectionItem.value?.getArray(), !(isFileAttachedInIndex[fileIndexPath] ?? false) {
            isFileAttachedInIndex[fileIndexPath] = true
            value.forEach { uploadedItem in
                if let name = uploadedItem["altText"] as? String, let id = uploadedItem["id"] as? String {
                    let media  = SSMedia(name: name, id: self.isPreviousForm ? "": id, mimeType: (uploadedItem["file"] as? String)?.fileMimeType(), serverUrl: uploadedItem["file"] as? String, moduleType: .forms)
                    FPFormDataHolder.shared.addFileAt(index:fileIndexPath, withMedia: media)
                }
            }
        }
        cell?.contentConfiguration = UIHostingConfiguration { [weak self] in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(FPFileAttachmentFieldCell(
                displayName: sectionItem.displayName ?? "",
                items: (FPFormDataHolder.shared.getFiledFilesArrayForSection(section: self.section)[fileIndexPath] ?? []).map(\.name),
                isViewOnly: self.isViewOnlyForm) { [weak self] in
                    guard let self else { return }
                    if !self.isViewOnlyForm{
                        self.attachmentIndex = fileIndexPath
                        self.addAttachmentTouched(sender: cell ?? UIView())
                    }
                } onItemsRemoved: { [weak self] index in
                    guard let self else { return }
                    if !self.isViewOnlyForm{
                        if let media = FPFormDataHolder.shared.getFiledFilesArrayForSection(section: self.section)[fileIndexPath]?[safe:index], FPUtility.isConnectedToNetwork() ||  media.id == nil  {
                            FPFormDataHolder.shared.removeMediaAt(indexPath: fileIndexPath, index: index)
                            self.formTableView.reloadData()
                        } else {
                            _  = FPUtility.showAlertController(title:FPLocalizationHelper.localize("alert_dialog_title"), message: FPLocalizationHelper.localize("msg_can_not_delete_attachment_offline")){}
                        }
                    }
                } onItemsClicked: { [weak self] item in
                    self?.fileItemDidTapped(item, fileIndexPath)
                })
        }
        .margins(.all, 0)

        return cell ?? UITableViewCell()
    }


    //MARK: get Radio Cell

    fileprivate func getRadioCellFor(tableView: UITableView, _ sectionItem: FPFieldDetails, _ indexPath: IndexPath)-> UITableViewCell {

        if isNew, let defaultVal = sectionItem.defaultValue, !defaultVal.trim.isEmpty, let val = sectionItem.value, val.trim.isEmpty{
            if sectionItem.getUIType() != .CHECKBOX {
                sectionItem.value = defaultVal
            }
        }

        let cell = tableView.dequeueReusableCell(withIdentifier: "FPRadioCheckboxFieldCell")
        cell?.backgroundColor = .clear
        cell?.selectionStyle = .none
        cell?.isUserInteractionEnabled = !self.isViewOnlyForm
        cell?.contentConfiguration = UIHostingConfiguration { [weak self] in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(FPRadioCheckboxFieldCell(
                isNew: self.isNew,
                fieldItem: sectionItem,
                section: section,
                tag: indexPath.row,
                arrOptions: self.getRadioOptions(section: section, row: indexPath.row, item: sectionItem)) { [weak self] value in
                    guard let self else { return }
                    FPFormDataHolder.shared.updateRowWith(value: value, inSection: self.section, atIndex: indexPath.row)
                    self.safeReloadRows([indexPath])
                })
        }
        .margins(.all, 0)
        return cell ?? UITableViewCell()
    }
    
    private func safeReloadRows(_ indexPaths: [IndexPath]) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let section = 0
            let tableViewRows = self.formTableView.numberOfRows(inSection: section)
            let dataSourceRows = FPFormDataHolder.shared.getFieldsCountFor(section: self.section)
            
            // If the counts don't match, reloadData is the only safe way to recover
            if tableViewRows != dataSourceRows {
                self.reloadFormTableSafely()
                return
            }
            
            // Filter paths to ensure they are within current bounds and belong to the correct section
            let validPaths = indexPaths.filter { $0.row >= 0 && $0.row < tableViewRows && $0.section == section }
            guard !validPaths.isEmpty else { return }

            // Same main-queue pass as the row-count check above: deferring again let the count change in
            // between, and reloadRows then throws "Invalid update: invalid number of rows".
            self.formTableView.beginUpdates()
            self.formTableView.reloadRows(at: validPaths, with: .automatic)
            self.formTableView.endUpdates()
        }
    }
    
    //MARK: get Input Cell
    
    fileprivate func getLabelCellFor(tableView: UITableView, _ sectionItem: FPFieldDetails, _ indexPath: IndexPath)->UITableViewCell{
        let cell = tableView.dequeueReusableCell(withIdentifier: "FPLabelFieldCell")
        cell?.backgroundColor = .clear
        cell?.selectionStyle = .none
        cell?.contentConfiguration = UIHostingConfiguration {
            FPLabelFieldCell(fieldItem: sectionItem)
        }
        .margins(.all, 0)
        FPFormDataHolder.shared.updateRowWith(value: sectionItem.displayName ?? "", inSection: section, atIndex: indexPath.row)
        cell?.isUserInteractionEnabled = !self.isViewOnlyForm
        return cell ?? UITableViewCell()
    }
    
    
    fileprivate func getTextCellFor(tableView: UITableView, _ sectionItem: FPFieldDetails, _ indexPath: IndexPath)->UITableViewCell{
        
        var datePmode:UIDatePicker.Mode = .date
        if sectionItem.getDataType() == .TIME {
            datePmode = .time
        }else if sectionItem.getDataType() == .DATE_TIME {
            datePmode = .dateAndTime
        }
        
        var fieldValue = util.fetchCompataibleSpecialCharsStringFromDB(strInput: sectionItem.value ?? "")
        if self.isNew, let defaultVal = sectionItem.defaultValue, !defaultVal.trim.isEmpty, let val = sectionItem.value, val.trim.isEmpty{
            fieldValue = util.fetchCompataibleSpecialCharsStringFromDB(strInput: defaultVal)
        }
        let cell = tableView.dequeueReusableCell(withIdentifier: "FPInputFieldCell")
        cell?.backgroundColor = .clear
        cell?.selectionStyle = .none
        cell?.isUserInteractionEnabled = !self.isViewOnlyForm
        cell?.contentConfiguration = UIHostingConfiguration { [weak self] in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(FPInputFieldCell(fieldItem: sectionItem, ticketId: self.ticketId, datePickerMode: datePmode, sectionIndex: section, fieldIndex: indexPath.row, isNew: self.isNew, fieldValue: fieldValue) { [weak self] fieldTemplateId, fieldSectionId in
                guard let self else { return }
                if sectionItem.getUIType() == .SCANNER {
                    self.linkingDelegate?
                        .openScannerField(baseVc: self, fieldTemplateId: fieldTemplateId)
                } else {
                    UserDefaults.currentScannerSectionId = fieldSectionId
                    self.linkingDelegate?
                        .openBarcodeScanner(isOverWriteAsset: true, baseVc: self, linkedAssets: [], fieldTemplateId: fieldTemplateId)
                }
            } onFieldInputChanged: { [weak self] sectionIndex, fieldIndex, pickerIndex, value, date, isSectionDuplicationField in
                self?.selectedValue(for: sectionIndex, fieldIndex: fieldIndex, pickerIndex: pickerIndex, value: value, date: date, isSectionDuplicationField: isSectionDuplicationField)
            } onBarcodeInputChanged: { [weak self] strBarcode in
                guard let self else { return }
                self.linkingDelegate?.openAssetDetailsForLinking(serialNumber: strBarcode, baseVc: self)
            })
        }
        .margins(.all, 0)
        return cell ?? UITableViewCell()
    }
    
    fileprivate func getDropDownCellFor(tableView: UITableView, _ sectionItem: FPFieldDetails, _ indexPath: IndexPath)->UITableViewCell{
        if let cell = tableView.dequeueReusableCell(withIdentifier: "FPDropDownTableViewCell")  as? FPDropDownTableViewCell {
            cell.isNew = self.isNew
            cell.configureCell(item: sectionItem, sectionIndex:section, tag: indexPath.row)
            cell.delegate = self
            cell.isUserInteractionEnabled = !self.isViewOnlyForm
            return cell
        }
        return UITableViewCell()
    }
    
    fileprivate func getTableCellFor(tableView: UITableView, _ sectionItem: FPFieldDetails, _ indexPath: IndexPath)->UITableViewCell{
        if let cell = tableView.dequeueReusableCell(withIdentifier: TABLE_CELL)  as? FPTableCollectionViewCell{
            cell.delegate = self
            cell.fpViewController = self
            cell.zenFormsDelegate = self.delegate
            cell.isNew = self.isNew
            cell.configureCell(with: sectionItem, sectionDetail: FPFormDataHolder.shared.getSection(at: self.section), indexPath:  IndexPath(row: indexPath.row, section: section), customForm: customForm)
            // View-only while the voice-recording sheet is up (a tap would open the table editor).
            // A read-only section still lets the table open (view-only) so its rows can be read.
            cell.isUserInteractionEnabled = !(self.isAnalysed || self.sectionAutofillIsViewOnly) || sectionItem.isAssetFormTable
            return cell
        }
        return UITableViewCell()
    }
    
    
    fileprivate func getChartCellFor(tableView: UITableView, _ sectionItem: FPFieldDetails, _ indexPath: IndexPath)->UITableViewCell{
        let cell = tableView.dequeueReusableCell(withIdentifier: "FPChartFieldCell")
        cell?.backgroundColor = .clear
        cell?.selectionStyle = .none
        // View-only while the voice-recording sheet is up (a tap would open the chart screen).
        cell?.isUserInteractionEnabled = !self.isViewOnlyForm
        var isNoChartData: Bool = false
        var linChartView: LineChartView?
        if let dictValue = sectionItem.value?.getDictonary(), !dictValue.isEmpty{
            var arrDatasets = [[String:Any]]()
            if let value = dictValue["datasets"] as? [[String:Any]]{
                arrDatasets.append(contentsOf: value)
            }
            var arrXLablels = [String]()
            if let lablels = dictValue["labels"] as? [String]{
                arrXLablels.append(contentsOf: lablels)
            }
            if arrDatasets.isEmpty{
                isNoChartData = true
            }
            linChartView =  util.renderSwiftChart(dictValue: dictValue, xLbls: arrXLablels)
        }else{
            isNoChartData = true
        }
        cell?.contentConfiguration = UIHostingConfiguration {
            FPChartFieldCell(
                displayName: sectionItem.displayName?.handleAndDisplayApostrophe() ?? "",
                isNoChartData: isNoChartData,
                linChartView: linChartView) { [weak self] in
                    self?.btnViewChartClickedAt(indexPth: indexPath)
                }
        }
        .margins(.all, 0)
        return cell ?? UITableViewCell()
    }
    
    fileprivate func getRadioButtonCellFor(tableView: UITableView, _ sectionItem: FPFieldDetails, _ indexPath: IndexPath)->UITableViewCell{
        if let cell = tableView.dequeueReusableCell(withIdentifier: SEGMENT_CELL) as? ReasonsCollectionViewCell {
            cell.delegate = self
            cell.fileInputDelegate = self
            cell.zenFormDelegate = self.delegate
            cell.isNew = self.isNew
            cell.customView.isAnalysed = self.isViewOnlyForm
            cell.configureCell(with: sectionItem, indexPath: IndexPath(row: indexPath.row, section: section))
            return cell
        }
        return UITableViewCell()
        
    }
    
    fileprivate func ngetRadioButtonCellFor(tableView: UITableView, _ sectionItem: FPFieldDetails, _ indexPath: IndexPath)->UITableViewCell{
        
        let fieldIndxPath = IndexPath(row: indexPath.row, section: section)

        let cell = tableView.dequeueReusableCell(withIdentifier: "FPDeficiencySegmentCell")
        cell?.backgroundColor = .clear
        cell?.selectionStyle = .none

        if let files = sectionItem.attachments?.getArray(){
            files.forEach { uploadedItem in
                if let name = uploadedItem["altText"] as? String{
                    if  uploadedItem["isDeleted"] as? Bool == false ||  uploadedItem["isDeleted"]  == nil {
                        let media  = SSMedia(name: name, id: uploadedItem["id"] as? String , mimeType: (uploadedItem["file"] as? String)?.fileMimeType(), serverUrl: uploadedItem["file"] as? String, moduleType: .forms)
                        if(!sectionItem.deletedFiles.contains(media.id ?? "")){
                            FPFormDataHolder.shared.addFileAt(index:fieldIndxPath, withMedia: media)
                        }
                    }
                }
            }
        }
        let reasons = sectionItem.getReasonsList(strJson: sectionItem.reasons ?? "")
        let reasonsComponent = FPReasonsComponent().preparedData(reasons ?? [FPReasons](), value: sectionItem.value, templateId: sectionItem.templateId ?? "")
        let isAnalysed = self.isViewOnlyForm
        cell?.contentConfiguration = UIHostingConfiguration {
            FPDeficiencySegmentCell(
                fieldItem: sectionItem,
                reasonsComponent: reasonsComponent,
                fieldIndexPath: fieldIndxPath,
                selectedIndex:  sectionItem.getSelectedIndex(reasonsComponent.value ?? ""),
                customReason: reasonsComponent.customReason?.description ?? "",
                items: (FPFormDataHolder.shared.getFiledFilesArray()[fieldIndxPath] ?? []).map(\.name),
                isViewOnly: isAnalysed) { [weak self] in
                    guard let self else { return }
                    if !self.isViewOnlyForm{
                        self.attachmentIndex = fieldIndxPath
                        self.isImageOnly = true
                        self.addAttachmentTouched(sender: cell ?? UIView())
                    }
                } onItemsRemoved: { [weak self] index in
                    guard let self else { return }
                    if !self.isViewOnlyForm{
                        if let media = FPFormDataHolder.shared.getFiledFilesArray()[fieldIndxPath]?[safe:index], FPUtility.isConnectedToNetwork() ||  media.id == nil  {
                            FPFormDataHolder.shared.removeMediaAt(indexPath: fieldIndxPath, index: index)
                            self.reloadCollectionAt(index: fieldIndxPath)
                        } else {
                            _  = FPUtility.showAlertController(title:FPLocalizationHelper.localize("alert_dialog_title"), message: FPLocalizationHelper.localize("msg_can_not_delete_attachment_offline")){}
                        }
                    }
                } onItemsClicked: { [weak self] index in
                    guard let self else { return }
                    self.fileItemDidTapped(index, fieldIndxPath)
                } triggerCollectionReload: { [weak self] in
                    self?.reloadCollectionAt(index: fieldIndxPath)
                } onTriggerMixpanelEvent: { [weak self] event in
                    self?.delegate?.mixpanelEvent(eventName: event, properties: nil)
                }
        }
        .margins(.all, 0)
        return cell ?? UITableViewCell()
    }
    
    
    fileprivate func getSignatureCellFor(tableView: UITableView, _ sectionItem: FPFieldDetails, _ indexPath: IndexPath)->UITableViewCell{
        let signatureIndexPath = IndexPath(row: indexPath.row, section: self.section)
        let cell = tableView.dequeueReusableCell(withIdentifier: "FPSignatureFieldCell")
        cell?.backgroundColor = .clear
        cell?.selectionStyle = .none
        let isAnalysed = self.isViewOnlyForm
        cell?.contentConfiguration = UIHostingConfiguration {
            FPSignatureFieldCell(
                fieldItem: sectionItem,
                fieldIndexPth: signatureIndexPath,
                isViewOnly: isAnalysed) { [weak self] in
                    guard let self else { return }
                    self.attachmentIndex = signatureIndexPath
                    let signatureViewController = FPSignatureViewController(nibName: "FPSignatureViewController", bundle: ZenFormsBundle.bundle)
                    signatureViewController.del = self
                    self.navigationController?.pushViewController(signatureViewController, animated: true)
                } onSignatureRemove: { [weak self] in
                    guard let self else { return }
                    FPFormDataHolder.shared.removeMediaAt(indexPath: signatureIndexPath, index: 0)
                    FPFormDataHolder.shared.updateRowWith(value: "", inSection: self.section, atIndex: indexPath.row)
                    self.reloadCollectionAt(index: indexPath)
                }
        }
        .margins(.all, 0)
        return cell ?? UITableViewCell()
    }
    
    
    @objc func btnViewChartClicked(_ sender: UIButton){
        let position = sender.convert(CGPoint.zero, to: self.formTableView)
        if let indexPth = self.formTableView.indexPathForRow(at: position), let sectionItem = FPFormDataHolder.shared.getRowForSection(self.section, at: indexPth.row) {
            let chartVc =  FPChartViewController(nibName: "FPChartViewController", bundle: ZenFormsBundle.bundle)
            chartVc.fieldItem = sectionItem
            chartVc.delegate = self
            chartVc.sectionIndex = self.section
            chartVc.fieldIndex = indexPth.row
            chartVc.isAnalysed = self.isAnalysed
            chartVc.isFromHistory = self.isFromHistory
            self.navigationController?.pushViewController(chartVc, animated: true)
        }
    }
    
    func btnViewChartClickedAt(indexPth:IndexPath){
        if let sectionItem = FPFormDataHolder.shared.getRowForSection(self.section, at: indexPth.row) {
            let chartVc =  FPChartViewController(nibName: "FPChartViewController", bundle: ZenFormsBundle.bundle)
            chartVc.fieldItem = sectionItem
            chartVc.delegate = self
            chartVc.sectionIndex = self.section
            chartVc.fieldIndex = indexPth.row
            chartVc.isAnalysed = self.isAnalysed
            chartVc.isFromHistory = self.isFromHistory
            self.navigationController?.pushViewController(chartVc, animated: true)
        }
    }
    
    func getRadioOptions(section:Int,row:Int, item: FPFieldDetails) -> [FPFieldOption] {
        var arrOptions = [FPFieldOption]()
        arrOptions = item.getRadioOptions(inSection: section, row: row, uiType: item.getUIType())
        if isNew, let defaultVal = item.defaultValue, !defaultVal.trim.isEmpty, let val = item.value, val.trim.isEmpty{
            var arrNewOptions = [FPFieldOption]()
            for option in arrOptions{
                var keyValue = option.key ?? ""
                if (keyValue.isEmpty){
                    keyValue = option.label ?? ""
                }
                var newOption = FPFieldOption(key: keyValue, label: option.label, value: option.value, isSelected: option.isSelected)
                newOption.isSelected = defaultVal == option.value
                arrNewOptions.append(newOption)
            }
            arrOptions = []
            arrOptions.append(contentsOf: arrNewOptions)
            
        }
        return arrOptions
    }
}

//MARK: Attachments Helper

extension FPFormViewController  {

    func showSectionMediaLimitAlert(forSection sectionIndex: Int) {
        let sectionName = FPFormDataHolder.shared.getSection(at: sectionIndex)?.displayName ?? ""
        _ = FPUtility.showAlertController(
            title: FPLocalizationHelper.localize("alert_dialog_title"),
            message: FPLocalizationHelper.localizeWith(args: [FPFormDataHolder.sectionLocalMediaCap, sectionName], key: "msg_section_media_limit_reached"),
            completion: nil
        )
    }

    func addAttachmentTouched(sender:UIView) {
        let sectionIndex = attachmentIndex?.section ?? self.section
        guard FPFormDataHolder.shared.canAddLocalMedia(toSection: sectionIndex) else {
            showSectionMediaLimitAlert(forSection: sectionIndex)
            return
        }
        let actionOptions = UIAlertController(title:FPLocalizationHelper.localize("lbl_attachment"), message: nil, preferredStyle: .actionSheet)
        let libraryAction = UIAlertAction(title: FPLocalizationHelper.localize("lbl_Library"), style: .default) { action in
            self.checkPermissionAndShowPhotoLibrary()
        }
        libraryAction.setValue(FPUtility.make("photo.stack"), forKey: "image")

        let cameraAction = UIAlertAction(title:  FPLocalizationHelper.localize("lbl_Camera"), style: .default) { action in
            if !UIImagePickerController.isSourceTypeAvailable(.camera) {
                FPUtility.showErrorMessage(nil, withTitle: "", withWarningMessage: FPLocalizationHelper.localize("No_Camera"))
            } else {
                self.checkPermissionAndShowCamera()
            }
        }
        cameraAction.setValue(FPUtility.make("camera"), forKey: "image")

        let documentAction = UIAlertAction(title: FPLocalizationHelper.localize("lbl_Document"), style: .default) { action in
            self.showDocumentPicker()
        }
        documentAction.setValue(FPUtility.make("document.badge.plus"), forKey: "image")

        let sketchAction = UIAlertAction(title: FPLocalizationHelper.localize("lbl_Sketch"), style: .default) { action in
            let viewController =  FPDrawViewController(nibName: "FPDrawViewController", bundle: ZenFormsBundle.bundle)
            viewController.delegate = self
            self.navigationController?.pushViewController(viewController, animated: true)
        }
        sketchAction.setValue(FPUtility.make("lasso"), forKey: "image")

        let cancelAction = UIAlertAction(title: FPLocalizationHelper.localize("Cancel"), style: .cancel, handler: nil)
        
        actionOptions.addAction(libraryAction)
        actionOptions.addAction(cameraAction)
        if !isImageOnly{
            actionOptions.addAction(documentAction)
        }
        actionOptions.addAction(sketchAction)
        actionOptions.addAction(cancelAction)
        actionOptions.applyLegacyActionSheetStyle()
        actionOptions.popoverPresentationController?.sourceView = sender
        self.navigationController?.present(actionOptions, animated: true, completion: nil)
    }
    
    func checkPermissionAndShowCamera() {
        let status:AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .authorized {
            OperationQueue.main.addOperation {
                self.showImagePickerForSourceType(sourceType: .camera)
            }
        } else if status == .denied {
            OperationQueue.main.addOperation {
                let alert = FPUtility.createAlertController(title: FPLocalizationHelper.localize("lbl_Permission_Denied"), andMessage: FPLocalizationHelper.localize("msg_cameraPermissionDenied"), withPositiveAction:FPLocalizationHelper.localize("lbl_Go_to_Settings"), andHandler:{ _ in
                    guard let settingsUrl = URL(string: UIApplication.openSettingsURLString) else {
                        return
                    }
                    if UIApplication.shared.canOpenURL(settingsUrl) {
                        UIApplication.shared.open(settingsUrl, completionHandler: { (success) in  })
                    }
                }, withNegativeAction:FPLocalizationHelper.localize("Cancel"), andHandler:nil)
                FPUtility.topViewController()?.present(alert, animated: true)
            }
            
        } else if status == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { granted in
                if granted {
                    OperationQueue.main.addOperation {
                        self.showImagePickerForSourceType(sourceType: .camera)
                    }
                }
            }
        }
    }
    
    func checkPermissionAndShowPhotoLibrary() {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .authorized {
            DispatchQueue.main.async {
                self.showPHImagePickerController()
            }
        } else if status == .limited {
            DispatchQueue.main.async {
                self.enbaleFullAccessPermission()
            }
        } else if status == .denied {
            OperationQueue.main.addOperation {
                let alert = FPUtility.createAlertController(title: FPLocalizationHelper.localize("lbl_Permission_Denied"), andMessage: FPLocalizationHelper.localize("msg_galleryPermissionDenied"), withPositiveAction:FPLocalizationHelper.localize("lbl_Go_to_Settings"), andHandler:{ _ in
                    guard let settingsUrl = URL(string: UIApplication.openSettingsURLString) else {
                        return
                    }
                    if UIApplication.shared.canOpenURL(settingsUrl) {
                        UIApplication.shared.open(settingsUrl, completionHandler: { (success) in  })
                    }
                    
                }, withNegativeAction:FPLocalizationHelper.localize("Cancel"), andHandler:nil)
                FPUtility.topViewController()?.present(alert, animated: true)
            }
            
        } else if status == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                if status == .authorized {
                    OperationQueue.main.addOperation {
                        self.showPHImagePickerController()
                    }
                }else if status == .limited {
                    DispatchQueue.main.async {
                        self.enbaleFullAccessPermission()
                    }
                }
            }
            
        }
    }
    
    func enbaleFullAccessPermission() {
        let alert = FPUtility.createAlertController(title: FPLocalizationHelper.localize("lbl_Permission_limited"), andMessage: FPLocalizationHelper.localize("msg_fullGalleryPermissionDenied"), withPositiveAction:FPLocalizationHelper.localize("lbl_Go_to_Settings"), andHandler:{ _ in
            guard let settingsUrl = URL(string: UIApplication.openSettingsURLString) else {
                return
            }
            if UIApplication.shared.canOpenURL(settingsUrl) {
                UIApplication.shared.open(settingsUrl, completionHandler: { (success) in  })
            }
        }, withNegativeAction:FPLocalizationHelper.localize("Cancel"), andHandler:nil)
        FPUtility.topViewController()?.present(alert, animated: true)
    }
    
    func showImagePickerForSourceType(sourceType:UIImagePickerController.SourceType) {
        let picker = UIImagePickerController()
        picker.delegate = self
        picker.allowsEditing = false
        picker.sourceType = sourceType
        picker.mediaTypes = ["public.image", "public.movie"]
        if isImageOnly{
            picker.mediaTypes = ["public.image"]
        }
        if sourceType == .camera {
            picker.showsCameraControls = true
        }
        self.present(picker, animated:true, completion:nil)
    }
    
    
    func showDocumentPicker() {
        DispatchQueue.main.async {
            let documentPicker = UIDocumentPickerViewController(documentTypes:FPUtility.getSupportedDocumentTypesForFileUpload(), in:.import)
            documentPicker.delegate = self
            documentPicker.modalPresentationStyle = .formSheet
            documentPicker.allowsMultipleSelection = true
            self.present(documentPicker, animated:true, completion:nil)
        }
        
    }
}

extension FPFormViewController: RadioButtonDelegate {
    func didSelectRadioButton(for sectionIndex: Int, fieldIndex: Int, value: String) {
        FPFormDataHolder.shared.updateRowWith(value: value, inSection: sectionIndex, atIndex: fieldIndex)
        hasDataChanges = true
    }
}

extension FPFormViewController: FPDynamicDataTypeCellDelegate {
    func selectedValue(for sectionIndex: Int, fieldIndex: Int, pickerIndex: Int?, value: String?, date: Date?, isSectionDuplicationField: Bool) {
        if isSectionDuplicationField, let nameValue = value, !nameValue.isEmpty{
            _  = FPUtility.showAlertController(title: FPLocalizationHelper.localize("alert_dialog_title"), andMessage: FPLocalizationHelper.localize("msg_SectionCreateConfirmation"), completion:nil, withPositiveAction: FPLocalizationHelper.localize("lbl_Proceed"), style: .default, andHandler: { action in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    self.proceedToDynamicSection(at: sectionIndex, section: nameValue)
                }
            }, withNegativeAction: FPLocalizationHelper.localize("Cancel"), style: .cancel, andHandler: nil, parentVC: self)
        }else{
            if let selectedDate = date {
                FPFormDataHolder.shared.updateRowWith(date: selectedDate, inSection: sectionIndex, atIndex: fieldIndex)
                hasDataChanges = true
            }else{
                FPFormDataHolder.shared.updateRowWith(value: value ?? "", inSection: sectionIndex, atIndex: fieldIndex)
                hasDataChanges = true
                if let sectionItem = FPFormDataHolder.shared.getRowForSection(sectionIndex, at: fieldIndex){
                    if  (sectionItem.getUIType() == .CHART) || (sectionItem.getUIType() == .DROPDOWN){
                        let fieldIP = IndexPath(row: fieldIndex, section: 0)
                        self.reloadCollectionAt(index: fieldIP)
                    }
                }
            }
        }
    }
}

extension FPFormViewController: UIPickerViewDataSource {
    func numberOfComponents(in pickerView: UIPickerView) -> Int {
        return 1
    }
    
    func pickerView(_ pickerView: UIPickerView, numberOfRowsInComponent component: Int) -> Int {
        return FPFormDataHolder.shared.getSectionCount()
    }
}

extension FPFormViewController: UIPickerViewDelegate {
    func pickerView(_ pickerView: UIPickerView, titleForRow row: Int, forComponent component: Int) -> String? {
        let sections = FPFormDataHolder.shared.getFormSections()
        return FPUtility.getSQLiteCompatibleStringValue(sections[safe:row]?.displayName ?? "", isForLocal: false)
    }
    
    func pickerView(_ pickerView: UIPickerView, didSelectRow row: Int, inComponent component: Int) {
        self.pickedSection = row
    }
    
    func pickedValue(index: Int) {
        let sections = FPFormDataHolder.shared.getFormSections()
        let value = FPUtility.getSQLiteCompatibleStringValue(sections[safe:index]?.displayName ?? "", isForLocal: false)
        self.txtFieldSection.text = value
        if value == FPLocalizationHelper.localize("SELECT") {
            self.txtFieldSection.text = ""
        }
        self.formTableView.reloadData()
    }
    
    func refreshSection(isSectionNameRefresh: Bool = false) {
        let sections = FPFormDataHolder.shared.getFormSections()
        let value = FPUtility.getSQLiteCompatibleStringValue(sections[safe:self.section]?.displayName ?? "", isForLocal: false)
        self.txtFieldSection.text = value
        self.lblCurrentSectionName.text = value
        if value == FPLocalizationHelper.localize("SELECT"){
            self.txtFieldSection.text = ""
        }
        if isSectionNameRefresh == false{
            self.formTableView.reloadData()
            if self.shownSection != self.section {
                self.shownSection = self.section
                // Open a new section at its first field. Setting contentOffset here does not hold: the rows get their
                // real heights afterwards and move it again.
                if self.formTableView.numberOfRows(inSection: 0) > 0 {
                    self.formTableView.scrollToRow(at: IndexPath(row: 0, section: 0), at: .top, animated: false)
                }
            }
        }
    }
}

extension FPFormViewController:FPCollectionCellDelegate{
    func attachFileAtTable(coloumnIndex: Int, tableIndexPath: IndexPath, collectionIndexPath: IndexPath, value:String,key:String) {
        if !self.isAnalysed{
            guard FPFormDataHolder.shared.canAddLocalMedia(toSection: collectionIndexPath.section) else {
                showSectionMediaLimitAlert(forSection: collectionIndexPath.section)
                return
            }
            self.tableAttachementcoloumnKey = key
            self.tableAttachementcoloumnIndex = coloumnIndex;
            self.tableAttachementChildIndexPath = tableIndexPath
            self.tableAttachementParentIndexPath =  collectionIndexPath
            let attachmentView =  TableAttachementView.instance
            attachmentView.parentViewController = self
            attachmentView.delegate = self
            attachmentView.attachmentValue = value
            attachmentView.sectionIndexForCapCheck = collectionIndexPath.section
            attachmentView.showAttachmentPicker()
        }
    }
    
    func reloadCollectionAt(index: IndexPath) {
        safeReloadRows([IndexPath(row: index.row, section: 0)])
    }

    func reloadCollection() {
        self.formTableView.reloadData()
    }
}

extension FPFormViewController: FPSignatureDelegate {
    func getSignatureImage(_ image: UIImage?) {
        guard let index = attachmentIndex, let image = image else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            do {
                let documentDirectory = try self.fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor:nil, create:false)
                let fileURL = documentDirectory.appendingPathComponent(FPUtility.generateImageFileName())
                guard let imageData = autoreleasepool(invoking: { image.pngData() }) else { return }
                self.fileManager.createFile(atPath: fileURL.path, contents: imageData, attributes: nil)
                let templateId = FPFormDataHolder.shared.getFieldTemplateId(inSection:index.section, atIndex: index.row)
                let media = SSMedia(name: fileURL.lastPathComponent, mimeType: fileURL.fileMimeType(), filePath: fileURL.path, templateId: templateId, moduleType: .forms)
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    FPFormDataHolder.shared.clearFileAt(index: index)
                    FPFormDataHolder.shared.addFileAt(index:index, withMedia: media)
                    FPFormDataHolder.shared.updateRowWith(value: fileURL.path, inSection: self.section, atIndex: index.row)
                    self.hasDataChanges = true
                    self.reloadCollectionAt(index: index)
                    self.attachmentIndex = nil
                }
            } catch {}
        }
    }
}

extension FPFormViewController:PFFileInputDelegate{
    func didAttachTap(at: IndexPath, sender: UIButton, isImageOnly: Bool) {
        if !self.isAnalysed{
            attachmentIndex = at
            self.isImageOnly = isImageOnly
            addAttachmentTouched(sender: sender)
        }
    }
}

// MARK: - UIImagePickerControllerDelegate

extension FPFormViewController: UIImagePickerControllerDelegate{
    
    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        attachmentIndex = nil
        picker.dismiss(animated: true, completion:nil)
    }
    
    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey : Any]) {
        picker.dismiss(animated: true) { [weak self] in
            guard let self = self else { return }
            if let index = self.attachmentIndex{
                self.attachmentIndex = nil
                let templateId = FPFormDataHolder.shared.getFieldTemplateId(inSection: index.section, atIndex: index.row)
                let mediaType = info[UIImagePickerController.InfoKey.mediaType] as? String
                if (mediaType == "public.movie") {
                    guard let mediaURL = info[UIImagePickerController.InfoKey.mediaURL] as? URL else {
                        return
                    }
                    if picker.sourceType == .camera {
                        UISaveVideoAtPathToSavedPhotosAlbum(mediaURL.path, nil, nil, nil)
                    }
                    DispatchQueue.global(qos: .utility).async { [weak self] in
                        guard let self = self else { return }
                        do {
                            let documentDirectory = try self.fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor:nil, create:true)
                            let fileURL = documentDirectory.appendingPathComponent(FPUtility.generateVideoFileName())
                            try FileManager.default.copyItem(at: mediaURL, to: fileURL)
                            let media = SSMedia(name: fileURL.lastPathComponent, mimeType: fileURL.fileMimeType(), filePath: fileURL.path, templateId: templateId, moduleType: .forms)
                            DispatchQueue.main.async { [weak self] in
                                guard let self = self else { return }
                                if FPFormDataHolder.shared.canAddLocalMedia(toSection: index.section) {
                                    FPFormDataHolder.shared.addFileAt(index:index, withMedia: media)
                                    self.hasDataChanges = true
                                } else {
                                    self.showSectionMediaLimitAlert(forSection: index.section)
                                }
                                self.reloadCollectionAt(index: index)
                            }
                        } catch {}
                    }

                }else{
                    var chosenImage = info[UIImagePickerController.InfoKey.originalImage] as? UIImage
                    if chosenImage == nil {
                        chosenImage = info[UIImagePickerController.InfoKey.editedImage] as? UIImage
                    }
                    // HEIC fallback: iOS 17+ / iOS 27 Beta may return nil for originalImage
                    // when the camera captures in HEIC format. imageURL provides the raw file.
                    if chosenImage == nil, let imageURL = info[UIImagePickerController.InfoKey.imageURL] as? URL {
                        chosenImage = UIImage(contentsOfFile: imageURL.path)
                    }
                    if picker.sourceType == .camera, let imageToSave = chosenImage {
                        UIImageWriteToSavedPhotosAlbum(imageToSave, nil, nil, nil)
                    }
                    guard let chosenImage = chosenImage else { return }
                    let metadata = picker.sourceType == .camera ? info[.mediaMetadata] as? [String: Any] : nil
                    DispatchQueue.global(qos: .utility).async { [weak self] in
                        guard let self = self else { return }
                        // 0.9 looks the same and is 2-3x smaller than 1.0 (less memory while saving, less disk until upload).
                        guard let imageData = autoreleasepool(invoking: { FPImageEXIFHelper.jpegData(from: chosenImage, metadata: metadata, compressionQuality: 0.9) }) else { return }
                        var savedFileURL: URL?
                        do {
                            let documentDirectory = try self.fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor:nil, create:true)
                            let fileURL = documentDirectory.appendingPathComponent(FPUtility.generateJPEGImageFileName())
                            savedFileURL = fileURL
                            try imageData.write(to: fileURL, options: .atomic)
                            let media = SSMedia(name: fileURL.lastPathComponent, mimeType: fileURL.fileMimeType(), filePath: fileURL.path, templateId: templateId, moduleType: .forms)
                            DispatchQueue.main.async { [weak self] in
                                guard let self = self else { return }
                                if FPFormDataHolder.shared.canAddLocalMedia(toSection: index.section) {
                                    FPFormDataHolder.shared.addFileAt(index:index, withMedia: media)
                                    self.hasDataChanges = true
                                } else {
                                    self.showSectionMediaLimitAlert(forSection: index.section)
                                }
                                self.reloadCollectionAt(index: index)
                            }
                        } catch {
                            FPUtility.logMediaWriteFailure(error, context: "FPFormViewController.camera")
                            if let filePath = savedFileURL?.path {
                                DispatchQueue.main.async {
                                    ZenForms.shared.failedFilesTrackingDelegate?.trackFailedUpload(filePath: filePath)
                                    FPFormDataHolder.shared.failedUploadFilePaths.append(filePath)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}


// MARK: - PHPickerViewController

extension FPFormViewController: PHPickerViewControllerDelegate{
    func showPHImagePickerController() {
        var configuration = PHPickerConfiguration(photoLibrary: PHPhotoLibrary.shared())
        let sectionIndex = attachmentIndex?.section ?? self.section
        if FPFormDataHolder.isSectionMediaLimitEnabled && FPFormDataHolder.sectionLocalMediaCap > 0 {
            let remaining = FPFormDataHolder.sectionLocalMediaCap - FPFormDataHolder.shared.localMediaCount(inSection: sectionIndex)
            configuration.selectionLimit = min(10, max(1, remaining))
        } else {
            configuration.selectionLimit = 10
        }
        configuration.filter = .any(of: [.images, .videos])
        if isImageOnly{
            configuration.filter = .images
        }
        let pickerViewController = PHPickerViewController(configuration: configuration)
        pickerViewController.modalPresentationStyle = .fullScreen
        pickerViewController.delegate = self
        self.present(pickerViewController, animated: true)
    }
    
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true) { [weak self] in
            guard let self = self else { return }
            guard !results.isEmpty else {
                self.attachmentIndex = nil
                return
            }
            guard let index = self.attachmentIndex else {
                return
            }
            self.attachmentIndex = nil
            let templateId = FPFormDataHolder.shared.getFieldTemplateId(inSection: index.section, atIndex: index.row)

            _ = FPUtility.showHUDWithMessage(FPLocalizationHelper.localize("lbl_Adding_PhotosVideos"), detailText: "")
            let group = DispatchGroup()
            let mediaQueue = DispatchQueue(label: "com.zentrades.fpform.media-collect")
            for result in results {
                group.enter()
                if result.itemProvider.hasItemConformingToTypeIdentifier(UTType.movie.identifier){
                    result.itemProvider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { [weak self] tempURL, error in
                        defer { group.leave() }
                        guard let self = self, let tempURL = tempURL else { return }
                        mediaQueue.sync {
                            autoreleasepool {
                                do {
                                    let documentDirectory = try self.fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor:nil, create:true)
                                    let fileURL = documentDirectory.appendingPathComponent(FPUtility.generateVideoFileName())
                                    try FileManager.default.copyItem(at: tempURL, to: fileURL)
                                    let media = SSMedia(name: fileURL.lastPathComponent, mimeType: fileURL.fileMimeType(), filePath: fileURL.path, templateId: templateId, moduleType: .forms)
                                    DispatchQueue.main.async { [weak self] in
                                        guard let self = self else { return }
                                        FPFormDataHolder.shared.addFileAt(index: index, withMedia: media)
                                        self.hasDataChanges = true
                                    }
                                } catch {}
                            }
                        }
                    }
                } else {
                    result.itemProvider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] tempURL, error in
                        defer { group.leave() }
                        guard let self = self, let tempURL = tempURL else { return }
                        mediaQueue.sync {
                            autoreleasepool {
                                do {
                                    let documentDirectory = try self.fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor:nil, create:true)
                                    let fileURL = documentDirectory.appendingPathComponent(FPUtility.generateJPEGImageFileName())
                                    try FileManager.default.copyItem(at: tempURL, to: fileURL)
                                    let media = SSMedia(name: fileURL.lastPathComponent, mimeType: fileURL.fileMimeType(), filePath: fileURL.path, templateId: templateId, moduleType: .forms)
                                    DispatchQueue.main.async { [weak self] in
                                        guard let self = self else { return }
                                        FPFormDataHolder.shared.addFileAt(index: index, withMedia: media)
                                        self.hasDataChanges = true
                                    }
                                } catch {}
                            }
                        }
                    }
                }
            }
            group.notify(queue: DispatchQueue.main) { [weak self] in
                FPUtility.hideHUD()
                self?.reloadCollectionAt(index: index)
            }
        }
    }
}

extension  FPFormViewController: UIDocumentPickerDelegate{
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        if let index = attachmentIndex, controller.documentPickerMode == .import {
            attachmentIndex = nil
            guard FPFormDataHolder.shared.canAddLocalMedia(toSection: index.section, count: urls.count) else {
                showSectionMediaLimitAlert(forSection: index.section)
                return
            }
            _ = FPUtility.showHUDWithMessage(FPLocalizationHelper.localize("lbl_AddingDocuments"), detailText:"")
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self = self else { return }
                var arrNames = [String]()
                var selectedMedia = [SSMedia]()
                for url in urls {
                    let fileFullName = url.lastPathComponent.removingPercentEncoding?.replacingOccurrences(of: " ", with: "_") ?? ""
                    let paths = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true)
                    let documentsPath = paths.first ?? ""
                    let filePath = (documentsPath as NSString).appendingPathComponent(FPUtility.generateDocFileName(originalName: fileFullName))
                    let tempUrl = URL(fileURLWithPath: filePath)
                    let UTI = FPUTI(withExtension: tempUrl.pathExtension).rawValue
                    let fileExtension = FPMedia.getExtensionWith(fileName: filePath.components(separatedBy: "/").last ?? "")
                    if fileExtension != "csv", !FPUtility.getSupportedDocumentTypesForFileUpload().contains(UTI) {
                        arrNames.append(filePath.components(separatedBy: "/").last ?? "")
                        continue
                    }
                    do {
                        let shouldStopAccessing = url.startAccessingSecurityScopedResource()
                        defer {
                            if shouldStopAccessing {
                                url.stopAccessingSecurityScopedResource()
                            }
                        }
                        if self.fileManager.fileExists(atPath: tempUrl.path) {
                            try self.fileManager.removeItem(atPath: tempUrl.path)
                        }
                        try self.fileManager.moveItem(at: url, to: tempUrl)
                        let templateId = FPFormDataHolder.shared.getFieldTemplateId(inSection: index.section, atIndex: index.row)
                        let media = SSMedia(name: tempUrl.lastPathComponent, mimeType: tempUrl.fileMimeType(), filePath: tempUrl.path, templateId: templateId, moduleType: .forms)
                        selectedMedia.append(media)
                    } catch {}
                }
                
                DispatchQueue.main.async { [weak self] in
                    FPUtility.hideHUD()
                    guard let self = self else { return }
                    selectedMedia.forEach { media in
                        FPFormDataHolder.shared.addFileAt(index:index, withMedia: media)
                    }
                    if !selectedMedia.isEmpty {
                        self.hasDataChanges = true
                    }
                    if arrNames.count > 0 {
                        let filesMsg = FPLocalizationHelper.localizeWith(args: [arrNames.joined(separator: ", ")], key: "msg_detectedExecutablesfiles")
                        _  = FPUtility.showAlertController(title: FPLocalizationHelper.localize("msg_executablesfilesNotSupported"), message:filesMsg, completion:nil)
                    }
                    self.reloadFormTableSafely()
                }
            }
        }
    }
    
    
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        attachmentIndex = nil
    }
    
}

extension FPFormViewController:  FPDrawHelper{
    func imageSelected(_ image: UIImage) {
        guard let index = attachmentIndex else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            var savedFileURL: URL?
            do {
                let documentDirectory = try self.fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor:nil, create:true)
                let fileURL = documentDirectory.appendingPathComponent(FPUtility.generateImageFileName())
                savedFileURL = fileURL
                guard let data = autoreleasepool(invoking: { image.pngData() }) else { return }
                try data.write(to: fileURL, options: .atomic)
                let templateId = FPFormDataHolder.shared.getFieldTemplateId(inSection: index.section , atIndex:index.row)
                let media = SSMedia(name: fileURL.lastPathComponent, mimeType: fileURL.fileMimeType(), filePath: fileURL.path, templateId: templateId, moduleType: .forms)
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    if FPFormDataHolder.shared.canAddLocalMedia(toSection: index.section) {
                        FPFormDataHolder.shared.addFileAt(index:index, withMedia: media)
                    } else {
                        self.showSectionMediaLimitAlert(forSection: index.section)
                    }
                    self.reloadCollectionAt(index: index)
                    self.attachmentIndex = nil
                }
            } catch {
                FPUtility.logMediaWriteFailure(error, context: "FPFormViewController.imageSelected")
                if let filePath = savedFileURL?.path {
                    ZenForms.shared.failedFilesTrackingDelegate?.trackFailedUpload(filePath: filePath)
                                FPFormDataHolder.shared.failedUploadFilePaths.append(filePath)
                }
            }
        }
    }
}

extension FPFormViewController: AttachmentPickerDelegate{
    
    func onMediaSave(mediaAdded: [SSMedia], mediaDeleted: [SSMedia]) {
        guard let columnKey = tableAttachementcoloumnKey else { return }
        let tableMedia = TableMedia(columnIndex: tableAttachementcoloumnIndex, key: columnKey, parentTableIndex: tableAttachementParentIndexPath, childTableIndex: tableAttachementChildIndexPath, mediaAdded: mediaAdded.filter({$0.id?.isEmpty ?? true}), mediaDeleted: mediaDeleted, formSessionId: FPFormDataHolder.shared.currentFormSessionId)
        FPFormDataHolder.shared.updateTableFieldValue(media: tableMedia)
        hasDataChanges = true
        self.formTableView.reloadData()
        
    }
}

//MARK: Asset  Linking

extension FPUtility{
    
    func feedAssetLinkingIfAny(form:FPForms?){
        let sections = form?.sections as? [FPSectionDetails] ?? []
        for section in sections {
            for field in section.fields {
                if field.getUIType() == .TABLE, let arrValue = field.value?.getArray(), !arrValue.isEmpty{
                    for dictValue in arrValue {
                        dictValue.forEach { dkey, dvalue in
                            if dkey == hiddenAssetIdColumnKey, let strValue = dvalue as? String, !strValue.isEmpty, let assetId = Int(strValue) {
                                let data = AssetFormMappingData()
                                data.assetId = NSNumber(value:assetId)
                                data.isAssetSynced = true
                                data.customFormId = FPUtility.getNumberValue(form?.objectId)
                                data.customFormLocalId = form?.sqliteId
                                data.fieldTemplateId =  field.templateId ?? "0"
                                data.tableRowLocalId  = dictValue["__localId__"] as? String
                                data.tableRowId  = dictValue["__id__"] as? String
                                data.isSyncedToServer = true
                                data.addLinking = true
                                data.deleteLinking = false
                                data.sectionTemplateId = section.templateId ?? "0"
                                data.formTemplateId = form?.templateId
                                data.isNotConfirmed = false
                                AssetFormLinkingDatabaseManager().upsert(item: data) { success in }
                            }
                        }
                    }
                }
            }
        }
    }
    
    static func findAssetSectionLinkingsFor(form:FPForms, linkingDelegate:ZenFormsAssetLinkingDelegate? = nil, synclinkingDelegate:ZenFormsSyncAssetLinkingDelegate? = nil,  completion: @escaping(()->Void)){
        var arrLinkings = [AssetFormMappingData]()
        if FPUtility.isConnectedToNetwork(), form.objectId == nil, form.sqliteId == nil{
            for linking in FPFormDataHolder.shared.arrLinkingDB{
                if linking.sectionLinking == true, linking.formTemplateId == form.templateId, linking.isAssetSynced == false {
                    arrLinkings.append(linking)
                }
            }
        }else{
            arrLinkings =  AssetFormLinkingDatabaseManager().fetchAssetSectionLinkigDataFor(customForm: form)
        }
        let group = DispatchGroup()
        group.enter()
        if arrLinkings.count > 0 {
            FPUtility().uploadAssetSectionRecurively(linkingDelegate:linkingDelegate, synclinkingDelegate: synclinkingDelegate, customform: form, arrLinkings: arrLinkings, currentindex: 0) {
                group.leave()
            }
        }else{
            group.leave()
        }
        group.notify(queue: DispatchQueue.main) {
            completion()
        }
    }

    
    
    static func findAssetLinkingsFor(form:FPForms, linkingDelegate:ZenFormsAssetLinkingDelegate? = nil, synclinkingDelegate:ZenFormsSyncAssetLinkingDelegate? = nil,  completion: @escaping (_ response: [String: Any]?) -> Void){
        guard isAssetENABLED, !ZenForms.assetInspectionEnabled || form.formType == .individualAsset else {
            completion([:])
            return
        }
        let arrAddDict = [[String:Any]]()
        var arrDeletedDict = [[String:Any]]()
        var assetLinkJson = [String:Any]()
        var arrLinkings = [AssetFormMappingData]()
        if FPUtility.isConnectedToNetwork(), form.objectId == nil, form.sqliteId == nil{
            for linking in FPFormDataHolder.shared.arrLinkingDB{
                if linking.addLinking == true, linking.formTemplateId == form.templateId, linking.isAssetSynced == false {
                    arrLinkings.append(linking)
                }
            }
        }else{
            arrLinkings =  AssetFormLinkingDatabaseManager().fetchAssetLinkigDataFor(customForm: form)
        }
        let deleteLinkings = arrLinkings.filter({ $0.deleteLinking == true})
        if deleteLinkings.count > 0 {
            arrDeletedDict = []
            for deletd in deleteLinkings {
                if deletd.isSyncedToServer == false{
                    var dict = [String:Any]()
                    dict["assetId"] = deletd.assetId
                    dict["fieldTemplateId"] = deletd.fieldTemplateId
                    arrDeletedDict.append(dict)
                }
            }
        }
        if !arrDeletedDict.isEmpty{
            assetLinkJson["remove"] = arrDeletedDict
        }
        let addLinkings = arrLinkings.filter({ $0.addLinking == true})
        let group = DispatchGroup()
        group.enter()
        if addLinkings.count > 0 {
            FPUtility().uploadAssetRecurively(linkingDelegate:linkingDelegate, synclinkingDelegate: synclinkingDelegate, customform: form, arrLinkings: addLinkings, arrAddDict: arrAddDict, currentindex: 0) { result in
                if !result.isEmpty{
                    assetLinkJson["add"] = result
                }
                group.leave()
            }
        }else{
            if FPUtility.isConnectedToNetwork(), form.objectId == nil, form.sqliteId == nil{
                var arrAddLocalDict = [[String:Any]]()
                for linking in FPFormDataHolder.shared.arrLinkingDB{
                    if linking.addLinking == true, linking.formTemplateId == form.templateId {
                        var dict = [String:Any]()
                        dict["assetId"] = linking.assetId
                        dict["fieldTemplateId"] = linking.fieldTemplateId
                        arrAddLocalDict.append(dict)
                    }
                }
                if !arrAddLocalDict.isEmpty{
                    assetLinkJson["add"] = arrAddLocalDict
                }
            }
            group.leave()
        }
        group.notify(queue: DispatchQueue.main) {
            self.findAssetSectionLinkingsFor(form: form, linkingDelegate: linkingDelegate, synclinkingDelegate: synclinkingDelegate) {
                completion(assetLinkJson)
            }
        }
    }
    
    
    func updateAssetIdForRow(customform: FPForms, linkingData:AssetFormMappingData){
        if let sectionFieldIndex = customform.sections?.firstIndex(where: { $0.templateId == linkingData.sectionTemplateId}), let assetSection = customform.sections?[safe:sectionFieldIndex]{
            if let assetFieldIndex = assetSection.fields.firstIndex(where: { $0.templateId == linkingData.fieldTemplateId}), let assetField = assetSection.fields[safe:assetFieldIndex], assetField.getUIType() == .TABLE{
                let arrValue =  assetField.value?.getArray().map { dict in
                    var newDict = dict
                    if dict["__localId__"] as? String == linkingData.tableRowLocalId{
                        for i in newDict.values.indices {
                            if let dkey = newDict.keys[i] as? String, dkey == hiddenAssetIdColumnKey{
                                newDict.values[i] = linkingData.assetId?.stringValue ?? ""
                            }
                        }
                    }
                    return newDict
                }
                let strValue = arrValue?.getJson()
                if  let _ = customform.sections?[safe:sectionFieldIndex]{
                    customform.sections?[sectionFieldIndex].fields[assetFieldIndex].value = strValue
                }
            }
        }
    }
    
    func uploadAssetRecurively(linkingDelegate:ZenFormsAssetLinkingDelegate?, synclinkingDelegate:ZenFormsSyncAssetLinkingDelegate?, customform: FPForms, arrLinkings:[AssetFormMappingData], arrAddDict:[[String:Any]], currentindex:Int, completion:@escaping(_ added:[[String:Any]])->Void){
        var arrAddDict = arrAddDict
        var currentindex = currentindex
        let group = DispatchGroup()
        if(arrLinkings.count > currentindex){
            let linking = arrLinkings[currentindex]
            if linking.isSyncedToServer == false{
                if linking.isAssetSynced == false{
                    group.enter()
                    if let _ = linkingDelegate{
                        linkingDelegate?.uploadAssetAndLink(assetLocalId: linking.assetLocalId ?? 0, completion: { assetObjectId in
                            if let assetObjectId = assetObjectId{
                                let updatedLinkData = linking
                                updatedLinkData.assetId = assetObjectId
                                updatedLinkData.isAssetSynced = true
                                updatedLinkData.isNotConfirmed = false
                                AssetFormLinkingDatabaseManager().upsert(item: updatedLinkData){ success in
                                    var dict = [String:Any]()
                                    dict["assetId"] = assetObjectId
                                    dict["fieldTemplateId"] = linking.fieldTemplateId
                                    arrAddDict.append(dict)
                                    currentindex = currentindex + 1
                                    self.updateAssetIdForRow(customform: customform, linkingData: updatedLinkData)
                                    group.leave()
                                    self.uploadAssetRecurively(linkingDelegate: linkingDelegate, synclinkingDelegate: synclinkingDelegate, customform: customform, arrLinkings: arrLinkings, arrAddDict: arrAddDict, currentindex: currentindex, completion: completion)
                                }
                            }else{
                                group.leave()
                                currentindex = currentindex + 1
                                self.uploadAssetRecurively(linkingDelegate: linkingDelegate, synclinkingDelegate: synclinkingDelegate, customform: customform, arrLinkings: arrLinkings, arrAddDict: arrAddDict, currentindex: currentindex, completion: completion)
                            }
                        })
                    }else  if let _ = synclinkingDelegate{
                        synclinkingDelegate?.uploadAssetAndLink(assetLocalId: linking.assetLocalId ?? 0, completion: { assetObjectId in
                            if let assetObjectId = assetObjectId{
                                let updatedLinkData = linking
                                updatedLinkData.assetId = assetObjectId
                                updatedLinkData.isAssetSynced = true
                                updatedLinkData.isNotConfirmed = false
                                AssetFormLinkingDatabaseManager().upsert(item: updatedLinkData){ success in
                                    var dict = [String:Any]()
                                    dict["assetId"] = assetObjectId
                                    dict["fieldTemplateId"] = linking.fieldTemplateId
                                    arrAddDict.append(dict)
                                    currentindex = currentindex + 1
                                    self.updateAssetIdForRow(customform: customform, linkingData: updatedLinkData)
                                    group.leave()
                                    self.uploadAssetRecurively(linkingDelegate: linkingDelegate, synclinkingDelegate: synclinkingDelegate, customform: customform, arrLinkings: arrLinkings, arrAddDict: arrAddDict, currentindex: currentindex, completion: completion)
                                }
                            }else{
                                group.leave()
                                currentindex = currentindex + 1
                                self.uploadAssetRecurively(linkingDelegate: linkingDelegate, synclinkingDelegate: synclinkingDelegate, customform: customform, arrLinkings: arrLinkings, arrAddDict: arrAddDict, currentindex: currentindex, completion: completion)
                            }
                        })
                    }else{
                        currentindex = currentindex + 1
                        self.uploadAssetRecurively(linkingDelegate: linkingDelegate, synclinkingDelegate: synclinkingDelegate, customform: customform, arrLinkings: arrLinkings, arrAddDict: arrAddDict, currentindex: currentindex, completion: completion)

                    }
                    
                }else{
                    var dict = [String:Any]()
                    dict["assetId"] = linking.assetId
                    dict["fieldTemplateId"] = linking.fieldTemplateId
                    arrAddDict.append(dict)
                    currentindex = currentindex + 1
                    self.uploadAssetRecurively(linkingDelegate: linkingDelegate, synclinkingDelegate: synclinkingDelegate, customform: customform, arrLinkings: arrLinkings, arrAddDict: arrAddDict, currentindex: currentindex, completion: completion)
                }
            }else{
                currentindex = currentindex + 1
                self.uploadAssetRecurively(linkingDelegate: linkingDelegate, synclinkingDelegate: synclinkingDelegate, customform: customform, arrLinkings: arrLinkings, arrAddDict: arrAddDict, currentindex: currentindex, completion: completion)
            }
        }else{
            completion(arrAddDict)
        }
    }
    
    func appendAssetIdFieldToSection(linkingData:AssetFormMappingData){
        var sectionTemplateId = ""
        if let secTemplateId = linkingData.sectionTemplateId{
            sectionTemplateId = secTemplateId
        }
        
        //edge case where we adding same type of asset via scanner in same fpform which causes incorrect payload
        if !sectionTemplateId.isEmpty,  let localSectionId = linkingData.sectionLocalId {
            if let secIndex = FPFormDataHolder.shared.customForm?.sections?.firstIndex(where: {$0.templateId == sectionTemplateId && $0.sqliteId == localSectionId}){
                if let sectionToUpdate = FPFormDataHolder.shared.customForm?.sections?[safe:secIndex], let assetId = linkingData.assetId, let sortPosition = sectionToUpdate.fields.last?.sortPosition{
                    let hiddenAssetField = FPFormDataHolder.shared.getHiddenAssetField(assetId: assetId, sortPostion: "\(sortPosition)1")
                    FPFormDataHolder.shared.customForm?.sections?[secIndex].fields.append(hiddenAssetField)
                    return
                }
            }
        }
        if let secIndex = FPFormDataHolder.shared.customForm?.sections?.firstIndex(where: { section in
            return sectionTemplateId.isEmpty ? section.sqliteId == linkingData.sectionLocalId :  (section.sqliteId == linkingData.sectionLocalId || section.templateId == linkingData.sectionTemplateId)
        }){
            if let sectionToUpdate = FPFormDataHolder.shared.customForm?.sections?[safe:secIndex], let assetId = linkingData.assetId, let sortPosition = sectionToUpdate.fields.last?.sortPosition{
                let hiddenAssetField = FPFormDataHolder.shared.getHiddenAssetField(assetId: assetId, sortPostion: "\(sortPosition)1")
                FPFormDataHolder.shared.customForm?.sections?[secIndex].fields.append(hiddenAssetField)
            }
        }
    }
    
    func uploadAssetSectionRecurively(linkingDelegate:ZenFormsAssetLinkingDelegate?, synclinkingDelegate:ZenFormsSyncAssetLinkingDelegate?, customform: FPForms, arrLinkings:[AssetFormMappingData], currentindex:Int, completion:@escaping(()->Void)){
        var currentindex = currentindex
        let group = DispatchGroup()
        if(arrLinkings.count > currentindex){
            let linking = arrLinkings[currentindex]
            if linking.isSyncedToServer == false{
                if linking.isAssetSynced == false{
                    group.enter()
                    if let _ = linkingDelegate{
                        linkingDelegate?.uploadAssetAndLink(assetLocalId: linking.assetLocalId ?? 0, completion: { assetObjectId in
                            if let assetObjectId = assetObjectId{
                                let updatedLinkData = linking
                                updatedLinkData.assetId = assetObjectId
                                updatedLinkData.isAssetSynced = true
                                updatedLinkData.isNotConfirmed = false
                                AssetFormLinkingDatabaseManager().upsertSectionAsset(item: updatedLinkData){ success in
                                    currentindex = currentindex + 1
                                    self.appendAssetIdFieldToSection(linkingData: updatedLinkData)
                                    group.leave()
                                    self.uploadAssetSectionRecurively(linkingDelegate: linkingDelegate, synclinkingDelegate: synclinkingDelegate, customform: customform, arrLinkings: arrLinkings, currentindex: currentindex, completion: completion)
                                }
                            }else{
                                group.leave()
                                currentindex = currentindex + 1
                                self.uploadAssetSectionRecurively(linkingDelegate: linkingDelegate, synclinkingDelegate: synclinkingDelegate, customform: customform, arrLinkings: arrLinkings, currentindex: currentindex, completion: completion)
                            }
                        })
                    }else  if let _ = synclinkingDelegate{
                        synclinkingDelegate?.uploadAssetAndLink(assetLocalId: linking.assetLocalId ?? 0, completion: { assetObjectId in
                            if let assetObjectId = assetObjectId{
                                let updatedLinkData = linking
                                updatedLinkData.assetId = assetObjectId
                                updatedLinkData.isAssetSynced = true
                                updatedLinkData.isNotConfirmed = false
                                AssetFormLinkingDatabaseManager().upsertSectionAsset(item: updatedLinkData){ success in
                                    currentindex = currentindex + 1
                                    self.appendAssetIdFieldToSection(linkingData: updatedLinkData)
                                    group.leave()
                                    self.uploadAssetSectionRecurively(linkingDelegate: linkingDelegate, synclinkingDelegate: synclinkingDelegate, customform: customform, arrLinkings: arrLinkings, currentindex: currentindex, completion: completion)
                                }
                            }else{
                                group.leave()
                                currentindex = currentindex + 1
                                self.uploadAssetSectionRecurively(linkingDelegate: linkingDelegate, synclinkingDelegate: synclinkingDelegate, customform: customform, arrLinkings: arrLinkings, currentindex: currentindex, completion: completion)
                            }
                        })
                    }else{
                        currentindex = currentindex + 1
                        self.uploadAssetSectionRecurively(linkingDelegate: linkingDelegate, synclinkingDelegate: synclinkingDelegate, customform: customform, arrLinkings: arrLinkings, currentindex: currentindex, completion: completion)
                    }
                    
                }else{
                    currentindex = currentindex + 1
                    self.uploadAssetSectionRecurively(linkingDelegate: linkingDelegate, synclinkingDelegate: synclinkingDelegate, customform: customform, arrLinkings: arrLinkings, currentindex: currentindex, completion: completion)
                }
            }else{
                currentindex = currentindex + 1
                self.uploadAssetSectionRecurively(linkingDelegate: linkingDelegate, synclinkingDelegate: synclinkingDelegate, customform: customform, arrLinkings: arrLinkings, currentindex: currentindex, completion: completion)
            }
        }else{
            completion()
        }
    }
}


extension UIButton {

    func updateInteraction(isEnabled:Bool) {
        self.isEnabled = isEnabled
        self.alpha = isEnabled ? 1.0 : 0.5
    }

}

// MARK: - Section speech autofill (ZTAIServices)
//
// One mic button per section header. Tap dictates the section's eligible fields in one
// pass; ZTFormAutofillCoordinator (ZTAIServices) — the same coordinator Customer/Asset/
// Equipment already use — drives capture, extraction, and the review sheet unchanged.
// FPFormAutofillContextBuilder/FPFormAutofillMatcher (Extra/FPFormAutofill.swift) supply
// the dynamic field map and option matching this form's runtime-defined keys need.
extension FPFormViewController {

    private static let sectionAutofillOnboardingSeenKey = "com.zentrades.zenforms.fpFormSectionAutofillOnboardingSeen"

    func setupSectionAutofill() {
        let coordinator = ZTFormAutofillCoordinator(
            documentType: .fpFormSection,
            fieldMapper: { [weak self] text in
                self?.mapSectionAutofillCandidates(from: text) ?? []
            },
            onApply: { [weak self] candidates in
                self?.applySectionAutofillCandidates(candidates)
            },
            onUndo: { [weak self] in
                self?.undoSectionAutofill()
            }
        )
        coordinator.allowsPhotoCapture = false
        coordinator.allowsBackgroundScroll = true
        coordinator.pickerInfoTitle = FPLocalizationHelper.localize("lbl_autofill_info_title")
        coordinator.pickerInfoMessage = FPLocalizationHelper.localize("lbl_autofill_section_info_message")
        // aiAnalyticsHandler(screen:) (what Customer/Asset/Equipment use) is main-app-only,
        // same reachability problem as presentWindowLevelAIOnboarding — so route through this
        // file's own existing analytics hook instead, same as every other event here
        // (FORM_SAVE_CLICKED, RESCAN_SECTION_CLICKED, etc.).
        coordinator.onAnalyticsEvent = { [weak self] eventName, properties in
            // aiAnalyticsHandler(screen:) stamps screen_name before forwarding (so Customer's
            // events read distinctly in analytics) — mixpanelEvent has no such wrapper, so do
            // the same stamping here.
            var stamped = properties
            stamped["screen_name"] = "FPForm Section"
            self?.delegate?.mixpanelEvent(eventName: eventName, properties: stamped)
        }
        coordinator.onSpeechLog = { [weak self] info in
            guard let self else { return }
            FPAutofillSpeechLog.send(screen: "FPForm Section", sectionIndex: self.sectionAutofillTargetSection, ticketId: self.ticketId,
                                     eligibleFields: FPFormAutofillContextBuilder.eligibleFields(forSection: self.sectionAutofillTargetSection).map { $0.label }, info: info)
        }
        self.sectionAutofillCoordinator = coordinator

        coordinator.$isSheetPresented
            .receive(on: DispatchQueue.main)
            .sink { [weak self] presented in
                ZTAutofillLogBuffer.sessionActive = presented
                self?.sectionAutofillSheetHostController?.view.isUserInteractionEnabled = presented
            }
            .store(in: &sectionAutofillCancellables)

        coordinator.$step
            .receive(on: DispatchQueue.main)
            .sink { [weak self] step in
                self?.updateSectionAutofillLock(for: step)
            }
            .store(in: &sectionAutofillCancellables)

        coordinator.$isSpeechSheetShowing
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isRecording in
                guard let self, self.sectionAutofillIsViewOnly != isRecording else { return }
                // Re-render the cells through the form's existing view-only path; the table
                // itself stays interactive so it can be scrolled while the user describes.
                self.sectionAutofillIsViewOnly = isRecording
                self.formTableView.reloadData()
                // Extra bottom scroll room, only while recording.
                FPAutofillScrollRoom.set(isRecording, for: self.formTableView, base: &self.sectionAutofillBaseBottomInset)
            }
            .store(in: &sectionAutofillCancellables)

        setupSectionAutofillSheetHost(coordinator: coordinator)
        setupSectionAutofillBannerHost(coordinator: coordinator)
        styleSectionAutofillButton()
        updateSectionAutofillButtonVisibility()
    }

    /// A tinted circular chip so the trigger reads as a distinct, tappable control rather
    /// than a plain glyph.
    @objc private func handleAutofillLogLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        #if DEBUG
        let selfTest: (() -> Void)? = { [weak self] in self?.runSectionAutofillSelfTest() }
        let selfTestAll: (() -> Void)? = { [weak self] in self?.runAllSectionsAutofillSelfTest() }
        let selfTestTemplates: (() -> Void)? = { [weak self] in self?.runAllTemplatesAutofillSelfTest() }
        #else
        let selfTest: (() -> Void)? = nil
        let selfTestAll: (() -> Void)? = nil
        let selfTestTemplates: (() -> Void)? = nil
        #endif
        FPAutofillLogShare.presentMenu(from: self, sourceView: btnSectionAutofill, runSelfTest: selfTest, runAllSelfTest: selfTestAll, runAllTemplatesSelfTest: selfTestTemplates)
    }

    private func styleSectionAutofillButton() {
        guard let button = btnSectionAutofill else { return }
        FPAutofillLogShare.attach(to: button, target: self, action: #selector(handleAutofillLogLongPress(_:)))
        let accent = UIColor(named: "BT-Primary") ?? .systemBlue
        button.tintColor = accent
        button.accessibilityLabel = FPLocalizationHelper.localize("lbl_autofill_section_button_a11y")
        button.backgroundColor = accent.withAlphaComponent(0.10)
        // Hardcoded, not bounds.height/2 — at this point in setup (called from
        // viewDidLoad) Auto Layout hasn't necessarily run yet, so bounds can still be
        // zero; the button's XIB constraints fix it at 36x36 (btnSectionAutofill /
        // "aiM-ic-frm"), so 18 is correct, not a guess.
        button.layer.cornerRadius = 18
        button.clipsToBounds = true
    }

    @IBAction func didTapSectionAutofill(_ sender: Any) {
        guard let coordinator = sectionAutofillCoordinator else { return }
        guard FPUtility.isConnectedToNetwork() else {
            // Autofill always runs in the cloud, so say so before the user records anything.
            _ = FPUtility.showAlertController(
                title: FPLocalizationHelper.localize("lbl_autofill_offline_title"),
                message: FPLocalizationHelper.localize("lbl_autofill_offline_message"),
                parentVC: self,
                completion: nil
            )
            return
        }
        UserDefaults.standard.set(true, forKey: Self.sectionAutofillOnboardingSeenKey)
        self.view.endEditing(true)

        sectionAutofillTargetSection = self.section
        let fields = FPFormAutofillContextBuilder.eligibleFields(forSection: sectionAutofillTargetSection)
        guard !fields.isEmpty else { return }

        // uniquingKeysWith: two fields sharing a template id must not trap; the first wins.
        sectionAutofillRowIndexByCandidateId = Dictionary(fields.compactMap { ctx in
            ctx.field.templateId.map { ($0, ctx.rowIndex) }
        }, uniquingKeysWith: { first, _ in first })
        sectionAutofillFieldsInFlight = fields
        FPAutofillSession.begin("section \(sectionAutofillTargetSection)")
        let context = FPFormAutofillContextBuilder.supplementalContext(for: fields)
        coordinator.supplementalFieldContext = context
        coordinator.speechVocabulary = FPFormAutofillContextBuilder.speechVocabulary(for: fields)
        autofillLog("[AUTOFILL] speech vocabulary (\(coordinator.speechVocabulary.count)): \(coordinator.speechVocabulary)")
        autofillLog("[AUTOFILL] started — section \(sectionAutofillTargetSection), \(fields.count) eligible field(s)\n<context>\n\(context)\n</context>")

        // openSheet() opens the same picker sheet Customer/Asset/Equipment use, with
        // allowsPhotoCapture = false so it shows only the "Speak" row (see
        // ZTFormAutofillBottomPanel.pickerView) — tapping it opens RecordScreen, the actual
        // mic/waveform capture UI, reused unchanged. Driving `step`/`selectSpeak()` directly
        // would bypass RecordScreen entirely (the panel has no dedicated UI for .listening
        // outside that sheet), so this indirection is intentional, not extra ceremony.
        // Always cloud: openSheet() writes the global CloudAPIConfiguration flag, so it must
        // be passed explicitly (the default `false` would also undo another screen's `true`).
        coordinator.openSheet(preferCloudForStructuredExtraction: true)
    }

    private func mapSectionAutofillCandidates(from rawJSON: String) -> [ZTAutofillCandidate] {
        // The coordinator calls this fieldMapper more than once per capture — first with
        // the raw spoken text itself, for its own live "preview" candidates while the real
        // extraction is still in flight, and only later with the model's actual JSON
        // response. Plain speech obviously isn't JSON; silently no-op on it rather than
        // logging a misleading "FAILED" for something that isn't a failure at all.
        guard rawJSON.trim.hasPrefix("{") else { return [] }

        autofillLog("[AUTOFILL] heard: \"\(sectionAutofillCoordinator?.liveTranscript ?? "?")\"")
        autofillLog("[AUTOFILL] raw extraction JSON:\n\(rawJSON)")

        guard let data = rawJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            autofillLog("[AUTOFILL] FAILED — response wasn't valid JSON")
            return []
        }
        guard let fieldsDict = obj["fields"] as? [String: Any] else {
            autofillLog("[AUTOFILL] FAILED — no \"fields\" object in the response (top-level keys: \(obj.keys.sorted()))")
            return []
        }
        autofillLog("[AUTOFILL] \"fields\" object from model: \(fieldsDict)")
        let optionHints = obj["optionHints"] as? [String: Any]

        var candidates: [ZTAutofillCandidate] = []
        for ctx in sectionAutofillFieldsInFlight {
            guard let templateId = ctx.field.templateId else { continue }
            var entry = FPFormAutofillAnswerLookup.answer(for: ctx.key, in: fieldsDict, allKeys: sectionAutofillFieldsInFlight.map { $0.key })
            if entry == nil, [.DROPDOWN, .RADIO, .BUTTON_RADIO, .CHECKBOX].contains(ctx.uiType),
               let hint = (optionHints?[ctx.key] as? String)?.trim, !hint.isEmpty {
                // The model put the answer under optionHints and left the field out of "fields".
                autofillLog("[AUTOFILL] \"\(ctx.label)\" missing from \"fields\" — using its optionHints value \"\(hint)\"")
                entry = hint
            }
            guard let rawEntry = entry else {
                continue // model didn't mention this label at all — not an error, just unheard
            }
            guard let rawValue = (rawEntry as? String)?.trim, !rawValue.isEmpty else {
                autofillLog("[AUTOFILL] SKIPPED \"\(ctx.label)\" — model returned \(type(of: rawEntry)) (\(rawEntry)), expected a non-empty String")
                continue
            }

            switch ctx.uiType {
            case .INPUT, .TEXTAREA:
                if ctx.dateFormatHint != nil {
                    // DATE/TIME/DATE_TIME/YEAR — the model was asked for a machine-readable
                    // format (see dateFormatHint); parse that into a Date, then store it the
                    // exact same way the manual date/time picker cell does
                    // (FPUtility.getStringWithTZFormat's UTC "yyyy-MM-dd'T'HH:mm:ss.SSSZ").
                    // A value that doesn't parse (model ignored the format instruction) is
                    // skipped rather than written as unparseable free text.
                    guard let date = FPFormAutofillDateParser.parse(rawValue, dataType: ctx.dataType) else {
                        autofillLog("[AUTOFILL] SKIPPED \"\(ctx.label)\" — couldn't parse \"\(rawValue)\" as \(ctx.dataType)")
                        continue
                    }
                    let stored = FPUtility.getStringWithTZFormat(date)
                    let display = FPFormAutofillDateParser.displayString(for: date, dataType: ctx.dataType) ?? rawValue
                    candidates.append(ZTAutofillCandidate(id: templateId, label: ctx.label, value: stored, displayValue: display))
                } else {
                    // dataType is only meaningful to check against for .INPUT — TEXTAREA
                    // has no numeric/date variant, it's always free text.
                    if ctx.uiType == .INPUT, ctx.dataType == .NUMERICAL, !FPFormAutofillNumericValidator.isValidNumericInput(rawValue) {
                        autofillLog("[AUTOFILL] SKIPPED \"\(ctx.label)\" — field is numeric but heard \"\(rawValue)\", which isn't a number")
                        continue
                    }
                    candidates.append(ZTAutofillCandidate(id: templateId, label: ctx.label, value: rawValue))
                }

            case .DROPDOWN, .RADIO, .BUTTON_RADIO:
                let hint = (optionHints?[ctx.key] as? String)?.trim
                autofillLog("[AUTOFILL] choice \"\(ctx.label)\": heard \"\(rawValue)\" hint=\(hint ?? "none") options=\(ctx.options.compactMap { $0.label })")
                guard let match = FPFormAutofillMatcher.rankedMatch(for: rawValue, options: ctx.options, hint: hint) else {
                    autofillLog("[AUTOFILL] SKIPPED \"\(ctx.label)\" — \"\(rawValue)\" didn't match any option: \(ctx.options.compactMap { $0.label })")
                    continue
                }
                guard let storedValue = match.best.value, !storedValue.isEmpty else {
                    // Template data: the option has a label but no stored value, so the manual picker would write "" too.
                    autofillLog("[AUTOFILL] SKIPPED \"\(ctx.label)\" — matched option \"\(match.best.label ?? "")\" has no stored value (template configuration)")
                    continue
                }
                autofillLog("[AUTOFILL] matched \"\(ctx.label)\" -> \"\(match.best.label ?? "")\" exact=\(match.isExact) alternatives=\(match.alternatives.compactMap { $0.label })")
                // `value` (storedValue) is what gets written to the field, matching the
                // format the manual UI already writes — often an internal option value/key,
                // not what a user typed as an option's label. Review always shows the human
                // label (match.best.label) via displayValue, never the raw storage value.
                //
                // A non-exact match also carries its runner-up options as `alternatives` —
                // the review sheet's "did you mean" chip picker — so a fuzzy guess is one
                // tap to correct instead of a re-record. Exact matches skip this entirely
                // (alternatives stays nil, needsCheck false) since there's nothing to check.
                var alternatives: [ZTAutofillAlternative]?
                if !match.isExact {
                    var alts = [ZTAutofillAlternative(value: storedValue, label: match.best.label ?? storedValue)]
                    for runnerUp in match.alternatives {
                        guard let runnerUpValue = runnerUp.value, !runnerUpValue.isEmpty else { continue }
                        alts.append(ZTAutofillAlternative(value: runnerUpValue, label: runnerUp.label ?? runnerUpValue))
                    }
                    alternatives = alts.count > 1 ? alts : nil
                }
                candidates.append(ZTAutofillCandidate(
                    id: templateId,
                    label: ctx.label,
                    value: storedValue,
                    needsCheck: !match.isExact,
                    displayValue: match.best.label,
                    alternatives: alternatives
                ))

            case .CHECKBOX:
                let multi = FPFormAutofillMatcher.multiMatch(for: rawValue, options: ctx.options)
                autofillLog("[AUTOFILL] multi-select \"\(ctx.label)\": heard \"\(rawValue)\" -> \(multi.options.compactMap { $0.label }) exact=\(multi.isExact)")
                var selection: [String: Bool] = [:]
                var matchedLabels: [String] = []
                for matched in multi.options {
                    guard let key = matched.key else { continue }
                    selection[key] = true
                    if let label = matched.label, !label.isEmpty { matchedLabels.append(label) }
                }
                var usedHint = false
                if selection.isEmpty, let hint = (optionHints?[ctx.key] as? String)?.trim, !hint.isEmpty {
                    for matched in FPFormAutofillMatcher.hintedOptions(for: hint, options: ctx.options) {
                        guard let key = matched.key else { continue }
                        selection[key] = true
                        if let label = matched.label, !label.isEmpty { matchedLabels.append(label) }
                        usedHint = true
                    }
                }
                guard !selection.isEmpty else {
                    autofillLog("[AUTOFILL] SKIPPED \"\(ctx.label)\" — none of \"\(rawValue)\" matched any option: \(ctx.options.compactMap { $0.label })")
                    continue
                }
                // value stays the JSON dict FPFormDataHolder expects for storage; review
                // shows the selected option labels instead (e.g. "2.3\" Pipe"), never the
                // raw JSON — that's what regressed before this fix.
                candidates.append(ZTAutofillCandidate(
                    id: templateId,
                    label: ctx.label,
                    value: selection.getJson(),
                    needsCheck: usedHint || !multi.isExact,
                    displayValue: matchedLabels.joined(separator: ", ")
                ))

            default:
                continue
            }
        }
        autofillLogSummary(
            prefix: "[AUTOFILL]",
            fields: sectionAutofillFieldsInFlight.map { ($0.label, $0.key) },
            answered: fieldsDict, candidates: candidates
        )
        autofillLog("[AUTOFILL] result — \(candidates.count) candidate(s): \(candidates.map { "\($0.label)=\($0.value)" })")
        return candidates
    }

    private func applySectionAutofillCandidates(_ candidates: [ZTAutofillCandidate]) {
        autofillLog("[AUTOFILL] applying \(candidates.count) accepted candidate(s) to section \(sectionAutofillTargetSection): \(candidates.map { "\($0.label)=\($0.value)" })")
        var touchedRows: [IndexPath] = []
        var undoEntries: [(row: Int, value: String, reasons: String, isRadio: Bool)] = []
        for candidate in candidates {
            guard let rowIndex = sectionAutofillRowIndexByCandidateId[candidate.id] else {
                autofillLog("[AUTOFILL] WARNING — accepted candidate \"\(candidate.label)\" has no known row index, skipping write")
                continue
            }

            // BUTTON_RADIO (the deficiency/reason segment control) must NOT go through the
            // plain value setter — that overload's BUTTON_RADIO branch treats `value` as a
            // file-attachment array and hardcodes field.value = "NO" (see
            // FPFormAutofillFieldEligibility's doc comment). The real segment-pick path,
            // which FPDeficiencySegmentCell.setValueFromSelectedIndex itself uses, is
            // updateRowWith(reasons:value:...) — pass the field's existing `reasons` JSON
            // through unchanged so only the selected segment value changes.
            let fieldContext = sectionAutofillFieldsInFlight.first { $0.field.templateId == candidate.id }
            if let current = FPFormDataHolder.shared.getRowForSection(sectionAutofillTargetSection, at: rowIndex) {
                undoEntries.append((rowIndex, current.value ?? "", current.reasons ?? "", fieldContext?.uiType == .BUTTON_RADIO))
            }
            if fieldContext?.uiType == .BUTTON_RADIO {
                FPFormDataHolder.shared.updateRowWith(
                    reasons: fieldContext?.field.reasons ?? "",
                    value: candidate.value,
                    inSection: sectionAutofillTargetSection,
                    atIndex: rowIndex
                )
            } else {
                FPFormDataHolder.shared.updateRowWith(value: candidate.value, inSection: sectionAutofillTargetSection, atIndex: rowIndex)
            }
            touchedRows.append(IndexPath(row: rowIndex, section: 0))
        }
        guard !touchedRows.isEmpty else { return }
        sectionAutofillUndoSnapshot = (sectionAutofillTargetSection, undoEntries)
        hasDataChanges = true
        // Only refresh the table if the target section is still the one on screen — if the
        // user somehow navigated away mid-flow, the data is already written correctly, but
        // reloading now would refresh the WRONG (currently visible) section's rows. It'll
        // render correctly whenever they come back to the target section.
        guard sectionAutofillTargetSection == self.section else { return }
        safeReloadRows(touchedRows)
    }

    /// The toast's Undo: writes back the values the last Fill replaced, through the same setters Fill used.
    private func undoSectionAutofill() {
        guard let snapshot = sectionAutofillUndoSnapshot else { return }
        sectionAutofillUndoSnapshot = nil
        autofillLog("[AUTOFILL] undo — restoring \(snapshot.entries.count) field(s) in section \(snapshot.section)")
        for entry in snapshot.entries {
            if entry.isRadio {
                FPFormDataHolder.shared.updateRowWith(reasons: entry.reasons, value: entry.value, inSection: snapshot.section, atIndex: entry.row)
            } else {
                FPFormDataHolder.shared.updateRowWith(value: entry.value, inSection: snapshot.section, atIndex: entry.row)
            }
        }
        guard snapshot.section == self.section else { return }
        safeReloadRows(snapshot.entries.map { IndexPath(row: $0.row, section: 0) })
    }

    // Same UserDefaults key `UserDefaults.isAIFeaturesEnabled` (crm/Extension + UserDefaults.swift)
    // reads/writes — ZenForms can't import that app-target extension (wrong dependency
    // direction), but it's backed by plain UserDefaults.standard, so reading the same key
    // directly is safe and requires no new coupling. Server-driven (CompanyDatabaseManager
    // writes it from the company's aiFeatures.enabled setting), not a local toggle.
    private static let aiFeaturesEnabledKey = "aiFeatures_enabled"
    private var isAIFeaturesEnabled: Bool {
        UserDefaults.standard.bool(forKey: Self.aiFeaturesEnabledKey)
    }

    func updateSectionAutofillButtonVisibility() {
        guard let button = btnSectionAutofill else { return }
        button.isHidden = !isAIFeaturesEnabled
    }

    private func updateSectionAutofillLock(for step: ZTFormAutofillCoordinator.Step) {
        let locked: Bool
        switch step {
        case .idle, .applied:
            locked = false
        default:
            locked = true
        }
        guard locked != sectionAutofillIsLocked else { return }
        sectionAutofillIsLocked = locked

        txtFieldSection.isUserInteractionEnabled = !locked
        if locked {
            btnPrevious.updateInteraction(isEnabled: false)
            btnNext.updateInteraction(isEnabled: false)
        } else {
            // Back to the normal state for this section (Previous is off on the first section,
            // Next on the last) instead of switching both on.
            handleSectionButtonsInteraction()
        }
        btnSectionAutofill.isUserInteractionEnabled = !locked
    }

    private func setupSectionAutofillSheetHost(coordinator: ZTFormAutofillCoordinator) {
        let hostView = ZTFormAutofillSheetHostView(coordinator: coordinator, panelTitle: FPLocalizationHelper.localize("lbl_autofill_section_panel_title"))
        let hostController = UIHostingController(rootView: AnyView(hostView))
        hostController.view.backgroundColor = .clear
        hostController.view.isUserInteractionEnabled = false
        hostController.view.translatesAutoresizingMaskIntoConstraints = false

        let container = FPAutofillTouchPassthroughView()
        container.backgroundColor = .clear
        container.translatesAutoresizingMaskIntoConstraints = false
        container.scrollTarget = formTableView
        container.stateProvider = { [weak coordinator] in
            guard let coordinator, coordinator.isSheetPresented else { return nil }
            return FPAutofillTouchPassthroughView.State(passesTouchesOutsidePanel: coordinator.isSpeechSheetShowing)
        }

        addChild(hostController)
        view.addSubview(container)
        container.addSubview(hostController.view)
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: view.topAnchor),
            container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hostController.view.topAnchor.constraint(equalTo: container.topAnchor),
            hostController.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hostController.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            hostController.view.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        hostController.didMove(toParent: self)
        sectionAutofillSheetHostController = hostController
    }

    private func setupSectionAutofillBannerHost(coordinator: ZTFormAutofillCoordinator) {
        let bannerView = ZTFormAutofillAppliedBannerView(coordinator: coordinator)
        let wrapped = AnyView(bannerView.padding(.horizontal, 16).padding(.bottom, 12))
        let hostController = UIHostingController(rootView: wrapped)
        // Only leading/trailing/bottom are pinned, so without this the host has 0 height
        // and taps on the toast's Undo and thumbs fall through to the form underneath.
        hostController.sizingOptions = .intrinsicContentSize
        hostController.view.backgroundColor = .clear
        hostController.view.translatesAutoresizingMaskIntoConstraints = false

        addChild(hostController)
        view.addSubview(hostController.view)
        // Anchored above viewBottom (the Previous/Section/Next bar) rather than
        // view.safeAreaLayoutGuide.bottomAnchor — that's the same bottom-of-screen space
        // viewBottom occupies on this screen, so the two were overlapping/clipping each other.
        NSLayoutConstraint.activate([
            hostController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hostController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hostController.view.bottomAnchor.constraint(equalTo: viewBottom.topAnchor)
        ])
        hostController.didMove(toParent: self)
        sectionAutofillBannerHostController = hostController
        // The host is sized to its content, and when no toast shows that is still a clear
        // strip of bottom padding that would swallow taps on the form above the bottom bar.
        // Only take touches while a toast is up.
        hostController.view.isUserInteractionEnabled = false
        coordinator.$feedbackToastState
            .receive(on: RunLoop.main)
            .sink { [weak hostController] toast in
                hostController?.view.isUserInteractionEnabled = toast != nil
            }
            .store(in: &sectionAutofillCancellables)
    }

    // MARK: First-time spotlight tour
    //
    // The main app's `presentWindowLevelAIOnboarding` helper isn't reachable here — it's
    // defined in the host app target, not in ZTAIServices, and ZenForms is a lower-level
    // package the app depends on, not the reverse. This presents the same ZTAIServices
    // view (`ZTAIOnboardingHostView`) directly, showing the "Auto Fill" step copy (same
    // one Customer/Asset/Equipment show — "Capture details from a photo or by dictating
    // with your voice..."), not the plain "mic/dictation" step copy, since this button
    // opens the whole autofill flow, not just speech-to-text. Its own UserDefaults flag
    // scopes this to the one new affordance.
    private func presentSectionAutofillOnboardingIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: Self.sectionAutofillOnboardingSeenKey) else { return }
        guard let button = btnSectionAutofill, !button.isHidden else { return }
        guard let window = view.window else { return }
        guard window.viewWithTag(Self.sectionAutofillOnboardingOverlayTag) == nil else { return }

        let hostView = ZTAIOnboardingHostView(
            shouldShow: true,
            showsAutofill: true,
            pendingStepKeys: ["autofill"],
            autofillSubtitleOverride: FPLocalizationHelper.localize("lbl_autofill_section_onboarding_subtitle"),
            showsOnDeviceBadgeNote: false,
            onDismiss: { [weak self] _ in
                UserDefaults.standard.set(true, forKey: Self.sectionAutofillOnboardingSeenKey)
                self?.removeSectionAutofillOnboardingOverlay()
            },
            onAbandon: { [weak self] in
                self?.removeSectionAutofillOnboardingOverlay()
            }
        )
        let hostController = UIHostingController(rootView: hostView)
        hostController.view.backgroundColor = .clear
        hostController.view.tag = Self.sectionAutofillOnboardingOverlayTag
        hostController.view.frame = window.bounds
        hostController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        window.addSubview(hostController.view)

        // Post the button's frame on the next runloop turn, after the overlay's
        // `.onReceive` subscription is live — posting synchronously here would be a
        // no-op, since NotificationCenter doesn't replay to a subscriber that isn't
        // wired up yet.
        DispatchQueue.main.async { [weak self] in
            self?.postSectionAutofillButtonFrameForOnboarding()
        }
    }

    private func removeSectionAutofillOnboardingOverlay() {
        view.window?.viewWithTag(Self.sectionAutofillOnboardingOverlayTag)?.removeFromSuperview()
    }

    private static var sectionAutofillOnboardingOverlayTag: Int { 987654 }

    private func postSectionAutofillButtonFrameForOnboarding() {
        guard let button = btnSectionAutofill, let window = view.window else { return }
        let frame = button.convert(button.bounds, to: window)
        // The "autofill" step only renders when autofillFrame is set (via
        // .ztAIAutofillButtonFrame), but ZTAIOnboardingHostView.activateIfReady() only ever
        // triggers off .ztAIMicButtonFrame/.ztAICleanupButtonFrame — it was built for a
        // multi-step tour where "mic" always accompanies "autofill". Since this one button
        // stands in for both here, post both notifications for the same frame so the tour
        // both activates and shows the (single) "autofill" step's copy.
        NotificationCenter.default.post(name: .ztAIMicButtonFrame, object: nil, userInfo: ["frame": frame])
        NotificationCenter.default.post(name: .ztAIAutofillButtonFrame, object: nil, userInfo: ["frame": frame])
    }
}

#if DEBUG
// MARK: - Autofill self-test (debug only)
extension FPFormViewController {
    /// Runs the self-test on every section of whatever form `FPFormDataHolder` currently holds and
    /// returns the report lines plus the pass / case totals.
    @MainActor
    fileprivate func selfTestSectionsOfLoadedForm(coordinator: ZTFormAutofillCoordinator) async -> (lines: [String], passed: Int, total: Int) {
        var lines: [String] = []
        var totalPassed = 0, totalCases = 0
        let sectionCount = FPFormDataHolder.shared.getSectionCount()
        for index in 0..<sectionCount {
            sectionAutofillTargetSection = index
            let contexts = FPFormAutofillContextBuilder.eligibleFields(forSection: index)
            let cases = FPAutofillSelfTest.fields(forSection: contexts)
            guard !cases.isEmpty else {
                lines.append("section \(index): no testable fields")
                continue
            }
            sectionAutofillRowIndexByCandidateId = Dictionary(contexts.compactMap { ctx in
                ctx.field.templateId.map { ($0, ctx.rowIndex) }
            }, uniquingKeysWith: { first, _ in first })
            sectionAutofillFieldsInFlight = contexts
            coordinator.supplementalFieldContext = FPFormAutofillContextBuilder.supplementalContext(for: contexts)
            coordinator.speechVocabulary = FPFormAutofillContextBuilder.speechVocabulary(for: contexts)
            FPAutofillSession.begin("SELF-TEST section \(index)")
            let summary = await FPAutofillSelfTest.run(title: "section \(index)", fields: cases, coordinator: coordinator) { sentence in
                coordinator.openSheet(preferCloudForStructuredExtraction: true)
                coordinator.handleSpokenText(sentence)
            }
            let firstLine = summary.components(separatedBy: "\n").first ?? summary
            let passedHere = Int(firstLine.components(separatedBy: " ").first ?? "") ?? 0
            totalPassed += passedHere
            totalCases += cases.count
            lines.append("section \(index): \(summary)")
            if passedHere != cases.count {
                // A failing section: keep what was said, what the model answered and how each field was
                // matched, so the failure can be reviewed without re-running it.
                lines.append("---- raw log for section \(index) (\(cases.count - passedHere) failure(s)) ----")
                lines.append(FPAutofillSelfTest.latestSessionLog())
                lines.append("---- end raw log ----")
            }
        }
        return (lines, totalPassed, totalCases)
    }

    /// Runs the self-test on every section of the open form and appends the results to
    /// `Documents/autofill-selftest-all.txt` (so a whole run can be read from a file).
    fileprivate func runAllSectionsAutofillSelfTest() {
        guard let coordinator = sectionAutofillCoordinator else { return }
        guard FPUtility.isConnectedToNetwork() else {
            _ = FPUtility.showAlertController(title: "Autofill self-test", message: "No internet connection.", parentVC: self, completion: nil)
            return
        }
        self.view.endEditing(true)
        let form = FPFormDataHolder.shared.customForm
        let formName = [form?.displayName, form?.name].compactMap { $0 }.first { !$0.trim.isEmpty } ?? "unknown"

        Task { @MainActor in
            let result = await selfTestSectionsOfLoadedForm(coordinator: coordinator)
            var report = ["=== \(formName) | language=\(UserDefaults.libCurrentLanguage) | \(FPFormDataHolder.shared.getSectionCount()) section(s) ==="]
            report += result.lines
            report.append("TOTAL: \(result.passed) of \(result.total) passed")
            FPAutofillSelfTest.appendReport(report.joined(separator: "\n") + "\n\n")
            _ = FPUtility.showAlertController(title: "Autofill self-test (all sections)", message: "\(result.passed) of \(result.total) passed — \(formName)", parentVC: self, completion: nil)
        }
    }

    /// Runs the self-test on every form template through the real open / close flow (see FPAutofillSweep).
    fileprivate func runAllTemplatesAutofillSelfTest() {
        self.view.endEditing(true)
        FPAutofillSweep.start(from: self)
    }

    /// Closes this form without saving, the same way "Yes" on the cancel alert does for a new form.
    @MainActor
    func sweepDiscard() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let finish = { [weak self] in
                guard let self else { continuation.resume(); return }
                AssetFormLinkingDatabaseManager().fetchAndRemoveNotConfirmedAssetLinkingForForm(FPFormDataHolder.shared.customForm)
                self.fpClearAllTableDrafts()
                self.dismiss(isRefreshNeeded: true)
                continuation.resume()
            }
            if let form = FPFormDataHolder.shared.customForm, form.sqliteId != nil {
                FPFormsServiceManager.deleteFormLocally(form: form, ticketId: self.ticketId ?? 0, moduleId: FPFormMduleId) { _, _ in
                    DispatchQueue.main.async { finish() }
                }
            } else {
                finish()
            }
        }
    }

    /// Runs the all-sections self-test on this (freshly opened) form, writes the report, then closes it.
    @MainActor
    func sweepTestAndDiscard(heading: String) async -> (passed: Int, total: Int) {
        var passed = 0, total = 0
        if let coordinator = sectionAutofillCoordinator {
            let result = await selfTestSectionsOfLoadedForm(coordinator: coordinator)
            passed = result.passed
            total = result.total
            var report = ["=== \(heading) | \(FPFormDataHolder.shared.getSectionCount()) section(s) ==="]
            report += result.lines
            report.append("TOTAL: \(result.passed) of \(result.total) passed")
            FPAutofillSelfTest.appendReport(report.joined(separator: "\n") + "\n\n")
        } else {
            FPAutofillSelfTest.appendReport("=== \(heading) ===\nautofill not available on this form\n\n")
        }
        await sweepDiscard()
        return (passed, total)
    }

    fileprivate func runSectionAutofillSelfTest() {
        guard let coordinator = sectionAutofillCoordinator else { return }
        guard FPUtility.isConnectedToNetwork() else {
            _ = FPUtility.showAlertController(title: "Autofill self-test", message: "No internet connection.", parentVC: self, completion: nil)
            return
        }
        self.view.endEditing(true)
        sectionAutofillTargetSection = self.section
        let contexts = FPFormAutofillContextBuilder.eligibleFields(forSection: sectionAutofillTargetSection)
        let cases = FPAutofillSelfTest.fields(forSection: contexts)
        guard !cases.isEmpty else {
            _ = FPUtility.showAlertController(title: "Autofill self-test", message: "No testable fields in this section.", parentVC: self, completion: nil)
            return
        }
        // Same preparation as a normal tap on the autofill button.
        sectionAutofillRowIndexByCandidateId = Dictionary(contexts.compactMap { ctx in
            ctx.field.templateId.map { ($0, ctx.rowIndex) }
        }, uniquingKeysWith: { first, _ in first })
        sectionAutofillFieldsInFlight = contexts
        coordinator.supplementalFieldContext = FPFormAutofillContextBuilder.supplementalContext(for: contexts)
        coordinator.speechVocabulary = FPFormAutofillContextBuilder.speechVocabulary(for: contexts)
        FPAutofillSession.begin("SELF-TEST section \(sectionAutofillTargetSection)")

        Task { @MainActor in
            let summary = await FPAutofillSelfTest.run(title: "section \(sectionAutofillTargetSection)", fields: cases, coordinator: coordinator) { sentence in
                coordinator.openSheet(preferCloudForStructuredExtraction: true)
                coordinator.handleSpokenText(sentence)
            }
            _ = FPUtility.showAlertController(title: "Autofill self-test", message: summary, parentVC: self, completion: nil)
        }
    }
}
#endif
