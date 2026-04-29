//
//  FPFormAccessibilityIdentifiers.swift
//  ZenForms
//
//  Central factory for FP Form accessibility identifiers used by XCUITest.
//  Identifiers are invisible to end users and do not affect VoiceOver
//  (which reads `accessibilityLabel`, not `accessibilityIdentifier`).
//

import Foundation

public enum FPFormAccessibilityIdentifiers {

    // MARK: - Form detail

    public static let fieldsTable   = "FPForm_FieldsTable"
    public static let saveButton    = "FPForm_SaveButton"
    public static let cancelButton  = "FPForm_CancelButton"

    public static func section(_ index: Int) -> String           { "FPForm_Section_\(index)" }
    public static func sectionTitle(_ index: Int) -> String      { "FPForm_Section_\(index)_Title" }

    // MARK: - Fields

    public static func field(_ key: String) -> String            { "FPForm_Field_\(key)" }
    public static func fieldValue(_ key: String) -> String       { "FPForm_Field_\(key)_Value" }
    public static func fieldTrigger(_ key: String) -> String     { "FPForm_Field_\(key)_Trigger" }
    /// Right-edge arrow on a ZTDropDown. Tapping this expands the options
    /// list without activating the built-in search textfield.
    public static func fieldTriggerArrow(_ key: String) -> String { "FPForm_Field_\(key)_TriggerArrow" }
    public static func fieldOption(_ key: String, _ option: String) -> String {
        "FPForm_Field_\(key)_Option_\(sanitizeOptionKey(option))"
    }
    public static func fieldError(_ key: String) -> String       { "FPForm_Field_\(key)_Error" }

    // MARK: - Table sub-screen

    public static func tableAddRow(_ key: String) -> String      { "FPForm_Field_\(key)_AddRow" }
    public static func tableRow(_ key: String, row: Int) -> String {
        "FPForm_Field_\(key)_Row_\(row)"
    }
    public static let tableEditFieldsTable = "FPForm_TableEdit_FieldsTable"
    public static let tableEditSaveButton  = "FPForm_TableEdit_SaveButton"
    /// Inner "Add Row" button on the table-edit screen (FPTableEditViewController).
    /// Distinct from the form-cell's _AddRow which opens the table-edit screen.
    public static let tableEditAddRowButton = "FPForm_TableEdit_AddRowButton"

    // MARK: - Edit-row sub-screen

    public static let editRowFieldsTable = "FPForm_EditRow_FieldsTable"

    // MARK: - Q&A table edit sub-screen

    public static let queAnsFieldsTable = "FPForm_QueAns_FieldsTable"

    // MARK: - Signature sub-screen

    public static func signatureCanvas(_ key: String) -> String  { "FPForm_Field_\(key)_SignatureCanvas" }
    public static func signatureSave(_ key: String) -> String    { "FPForm_Field_\(key)_SignatureSave" }

    // Signature sub-screen runs modally and doesn't know which field triggered it,
    // so generic identifiers are used on the VC itself.
    public static let signatureCanvasGlobal  = "FPForm_Signature_Canvas"
    public static let signatureSaveGlobal    = "FPForm_Signature_SaveButton"
    public static let signatureClearGlobal   = "FPForm_Signature_ClearButton"

    // MARK: - Attachment / media triggers

    public static func chooseAttachment(_ key: String) -> String { "FPForm_Field_\(key)_ChooseAttachment" }
    // Kept for future specs that differentiate photo vs file sources; unused by the
    // current "1 automation" test which uses `chooseAttachment` only.
    public static func choosePhoto(_ key: String) -> String      { "FPForm_Field_\(key)_ChoosePhoto" }
    public static func chooseFile(_ key: String) -> String       { "FPForm_Field_\(key)_ChooseFile" }

    // MARK: - Chart sub-screen

    public static func configureChart(_ key: String) -> String   { "FPForm_Field_\(key)_ConfigureChart" }

    // FPChartViewController — top-level chart screen
    public static let chartSettingsButton       = "FPForm_Chart_SettingsButton"
    public static let chartAddDatasetButton     = "FPForm_Chart_AddDatasetButton"
    public static let chartSaveButton           = "FPForm_Chart_SaveButton"
    public static let chartDatasetCollection    = "FPForm_Chart_DatasetCollection"
    /// Cell within `collDatasets`. section=0 is the header row; section>=1 are
    /// dataset rows. row=0 color, row=1 delete, row=2 dataset name, row>=3 are
    /// per-x-label numeric values.
    public static func chartDatasetCell(section: Int, row: Int) -> String {
        "FPForm_Chart_Dataset_s\(section)_r\(row)"
    }

    // ConfigureChartViewController — settings sheet
    public static let chartConfigTitleField     = "FPForm_ChartConfig_TitleField"
    public static let chartConfigXAxisField     = "FPForm_ChartConfig_XAxisField"
    public static let chartConfigYAxisField     = "FPForm_ChartConfig_YAxisField"
    public static let chartConfigAddLabelButton = "FPForm_ChartConfig_AddLabelButton"
    public static let chartConfigDoneButton     = "FPForm_ChartConfig_DoneButton"
    public static let chartConfigCancelButton   = "FPForm_ChartConfig_CancelButton"
    public static func chartConfigLabelRow(index: Int) -> String {
        "FPForm_ChartConfig_LabelRow_\(index)"
    }

    // Legacy / unused — retained for backwards-compatibility with existing call sites.
    public static let chartDatasetTrigger       = "FPForm_Chart_DatasetTrigger"
    public static let chartColorPickerEntry     = "FPForm_Chart_ColorPickerEntry"
    public static func chartColorSwatch(_ hex: String) -> String {
        "FPForm_Chart_ColorSwatch_\(sanitizeOptionKey(hex))"
    }

    // MARK: - Draw / duplicate-row sub-screens

    public static let drawCanvas          = "FPForm_Draw_Canvas"
    public static let duplicateRowConfirm = "FPForm_DuplicateRow_Confirm"
    public static let duplicateRowCancel  = "FPForm_DuplicateRow_Cancel"

    // MARK: - Deficiency sub-flow (handler deferred; hooks reserved)

    public static func linkDeficiency(_ key: String) -> String   { "FPForm_Field_\(key)_LinkDeficiency" }
    public static let deficiencyCreateNew = "FPForm_Deficiency_CreateNew"
    public static let deficiencySearch    = "FPForm_Deficiency_Search"

    // MARK: - Sanitization

    /// Sanitizes an option key (or color hex, dataset name, etc.) for use in an
    /// accessibility identifier. Non-alphanumeric characters are replaced with `_`
    /// so the identifier stays machine-addressable across the cross-repo seam.
    /// Both this package and the iOS test call this helper so option ids match.
    public static func sanitizeOptionKey(_ raw: String) -> String {
        let scalars = raw.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : "_"
        }
        return String(scalars)
    }
}
