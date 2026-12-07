//
//  FPAssetFormTableViewController.swift
//  ZenForms
//
//  Read-only view of a compliance form's asset form table (`options.isAssetFormTable`). The server fills the
//  rows live from the asset forms grouped under the compliance form, one row per asset form.
//

import UIKit
import SwiftUI

final class FPAssetFormTableViewController: UITableViewController {

    private struct Column {
        let name: String
        let header: String
    }

    private static let serialNumberAliases: Set<String> = [
        "serialnumber", "serialno", "serialnum", "numerodeserie", "numeroserie"
    ]

    /// Columns that carry ids for the app, never shown.
    static let hiddenColumnNames: Set<String> = ["fpFormId", "assetId"]

    private let titleText: String?
    private let serialNumberColumn: Column?
    private let columns: [Column]
    private let rows: [[String: Any]]
    private let ticketId: NSNumber?
    private let isParentEditable: Bool

    init(field: FPFieldDetails, title: String?, ticketId: NSNumber?, isParentEditable: Bool) {
        self.titleText = title
        self.ticketId = ticketId
        self.isParentEditable = isParentEditable
        let options = field.getOptionsDictionary() ?? [:]
        var visibleColumns: [Column] = (options["columns"] as? [[String: Any]] ?? []).compactMap { column in
            guard let name = column["name"] as? String, !Self.hiddenColumnNames.contains(name),
                  (column["uiType"] as? String) != "HIDDEN" else { return nil }
            let header = column["displayName"] as? String
            return Column(name: name, header: header.flatMap { $0.isEmpty ? nil : $0 } ?? name)
        }
        let serialIndex = visibleColumns.firstIndex { $0.name == "serial_number" }
            ?? visibleColumns.firstIndex { Self.isSerialNumber($0.name) }
            ?? visibleColumns.firstIndex { Self.isSerialNumber($0.header) }
        if let serialIndex {
            serialNumberColumn = visibleColumns.remove(at: serialIndex)
        } else {
            serialNumberColumn = nil
        }
        columns = visibleColumns
        if let data = field.value?.data(using: .utf8),
           let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            rows = parsed
        } else {
            rows = []
        }
        super.init(style: .insetGrouped)
    }

    private static func isSerialNumber(_ name: String) -> Bool {
        let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return serialNumberAliases.contains(String(folded.filter(\.isLetter)))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = titleText
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: FPLocalizationHelper.localize("Cancel"), style: .plain, target: self, action: #selector(close))
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "row")
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 180
        tableView.separatorStyle = .none
        tableView.sectionHeaderTopPadding = 0
        tableView.sectionHeaderHeight = .leastNonzeroMagnitude
        tableView.sectionFooterHeight = 12
        tableView.estimatedSectionHeaderHeight = 0
        tableView.estimatedSectionFooterHeight = 0
        tableView.contentInset.top = 12
        if rows.isEmpty {
            let label = UILabel()
            label.text = FPLocalizationHelper.localize("msg_no_grouped_asset_forms")
            label.textAlignment = .center
            label.numberOfLines = 0
            label.textColor = .secondaryLabel
            label.font = .preferredFont(forTextStyle: .body)
            tableView.backgroundView = label
        }
    }

    @objc private func close() {
        dismiss(animated: true)
    }

    /// A missing or null cell shows blank.
    private func text(_ row: [String: Any], _ column: Column) -> String {
        switch row[column.name] {
        // Stored values encode special characters ("/" as __X2F__ and so on); show them decoded.
        case let value as String: return FPUtility().fetchCompataibleSpecialCharsStringFromDB(strInput: value)
        case let value as NSNumber: return value.stringValue
        case nil, is NSNull: return ""
        case let value?: return "\(value)"
        }
    }

    private static func formId(_ row: [String: Any]) -> String? {
        switch row["fpFormId"] {
        case let value as String where !value.isEmpty: return value
        case let value as NSNumber: return value.stringValue
        default: return nil
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        rows.count
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        1
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath)
        let row = rows[indexPath.section]
        let serialNumber = serialNumberColumn.map { RowContent.Field(label: $0.header, value: text(row, $0)) }
        let fields = columns.map { RowContent.Field(label: $0.header, value: text(row, $0)) }
        cell.contentConfiguration = UIHostingConfiguration {
            RowContent(serialNumber: serialNumber, fields: fields)
        }
        .margins(.horizontal, 16)
        .margins(.vertical, 12)
        let hasForm = Self.formId(row) != nil
        cell.accessoryType = hasForm ? .disclosureIndicator : .none
        cell.selectionStyle = hasForm ? .default : .none
        return cell
    }

    private struct RowContent: View {
        struct Field {
            let label: String
            let value: String

            var displayValue: String { value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "—" : value }
        }

        let serialNumber: Field?
        let fields: [Field]

        @Environment(\.dynamicTypeSize) private var dynamicTypeSize

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                if let serialNumber {
                    serialHeader(serialNumber)
                }
                if !fields.isEmpty {
                    LazyVGrid(columns: [
                        GridItem(dynamicTypeSize.isAccessibilitySize ? .flexible() : .adaptive(minimum: 200),
                                 spacing: 16, alignment: .topLeading)
                    ], alignment: .leading, spacing: 8) {
                        ForEach(Array(fields.enumerated()), id: \.offset) { _, field in
                            let label = SwiftUI.Text(verbatim: field.label)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                            let value = SwiftUI.Text(verbatim: field.displayValue).foregroundColor(.primary)
                            SwiftUI.Text("\(label): \(value)")
                                .font(.subheadline)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        private func serialHeader(_ serialNumber: Field) -> some View {
            let label = SwiftUI.Text(verbatim: serialNumber.label)
                .font(.footnote.weight(.medium))
                .foregroundColor(.secondary)
            let value = SwiftUI.Text(verbatim: serialNumber.displayValue).font(.headline)
            let fullHeader = SwiftUI.Text("\(label): \(value)")
            return Group {
                if dynamicTypeSize.isAccessibilitySize {
                    fullHeader.fixedSize(horizontal: false, vertical: true)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        SwiftUI.Text("\(label):").layoutPriority(1)
                        value.truncationMode(.middle)
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color(uiColor: .systemBlue).opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(fullHeader)
            .accessibilityAddTraits(.isHeader)
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let id = rows[safe: indexPath.section].flatMap(Self.formId), let ticketId,
              let open = ZenForms.openAssetForm else { return }
        guard isParentEditable else { open(id, ticketId); return }
        let alert = UIAlertController(title: nil, message: FPLocalizationHelper.localize("msg_open_asset_form_confirm"), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: FPLocalizationHelper.localize("Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: FPLocalizationHelper.localize("OK"), style: .default) { _ in open(id, ticketId) })
        present(alert, animated: true)
    }
}
