import Foundation

let root = URL(fileURLWithPath: CommandLine.arguments[1])
var checks = 0
func check(_ condition: Bool, _ message: String) {
    guard condition else { fatalError(message) }
    checks += 1
}
for name in ["asset-auto-populate-token-spec", "inspection-schedule-token-spec"] {
    let data = try Data(contentsOf: root.appendingPathComponent(name + ".json"))
    let fixture = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    for item in fixture["cases"] as! [[String: Any]] {
        let id = item["id"] as! String
        for zoneName in ["UTC", "Asia/Kolkata", "America/Los_Angeles"] {
            let asset = item["asset"] as! [String: Any]
            let expected = item["expected"] as! [String: Any]
            let tokens: [String: [String: String]]
            if name.hasPrefix("asset-") {
                let zone = TimeZone(identifier: item["timeZone"] as? String ?? zoneName)!
                tokens = FPAssetTokens.build(FPAssetTokenContext(asset: asset, assetType: item["assetType"] as? [String: Any]), timeZone: zone)
                for source in ["ASSET", "ASSET_CUSTOM_FIELD"] {
                    check(tokens[source] == expected[source] as? [String: String], "\(id) \(zoneName) \(source): \(tokens[source]!) != \(expected[source]!)")
                }
            } else {
                let values = FPAssetTokens.schedules(asset: asset, ticketAsset: item["ticketAsset"] as! [String: Any], today: item["today"] as! String)
                check(values == expected as? [String: String], "\(id): \(values) != \(expected)")
                tokens = ["INSPECTION_SCHEDULE": values]
            }
            for lookup in item["lookups"] as? [[String: String]] ?? [] {
                check(FPAssetTokens.lookup(tokens, source: lookup["entityType"]!, entity: lookup["entity"]!) == lookup["value"]!, "\(id): lookup \(lookup)")
            }
        }
    }
}
print("Asset/schedule fixtures passed: \(checks) assertions across 3 time zones")

let normal = FPAssetTokens.build(FPAssetTokenContext(asset: ["serialNumber": "AB 12", "customFieldValues": [["name": " Rated_Flow ", "uiType": "INPUT", "dataType": "NUMBER", "value": 0]]]))
check(FPAssetTokens.lookup(normal, source: "ASSET_CUSTOM_FIELD", entity: " RATED_FLOW ") == "0", "Custom names normalize whitespace and case")
check(FPAssetTokens.lookup(normal, source: "ASSET", entity: "SERIALNUMBER").isEmpty, "Asset keys remain case sensitive")
check(FPAssetTokens.lookup(normal, source: "UNKNOWN", entity: "serialNumber").isEmpty, "Unknown source is safe")
check(FPAssetTokens.build(FPAssetTokenContext(asset: [:]))["INSPECTION_SCHEDULE"] == [:], "New offline asset has no schedule dates")
for frequency: Any in [0, -1, 1.5, "invalid", NSNull()] {
    let asset: [String: Any] = ["inspectionDates": ["bySchedule": [["scheduleId": 1, "status": "ACTIVE"]]]]
    let visit: [String: Any] = ["inspectionSchedules": [["inspectionScheduleId": 1, "status": "ACTIVE", "frequencyUnit": "MONTHLY", "frequencyValue": frequency, "recurrenceType": "ROLLING"]]]
    let result = FPAssetTokens.schedules(asset: asset, ticketAsset: visit, today: "2024-01-31")
    check(result["inspectionSchedule.1.next"] == "02/29/2024", "Invalid frequency defaults to one")
}
print("Additional edge cases passed; total assertions: \(checks)")

let timestampAsset: [String: Any] = [
    "inspectionDates": ["bySchedule": [
        ["scheduleId": 1, "status": "ACTIVE", "lastInspectionDate": 1_706_659_200_000,
         "nextInspectionDate": "1709164800000"]
    ]]
]
let savedDates = FPAssetTokens.schedules(asset: timestampAsset, ticketAsset: [:], today: "2024-02-01")
check(savedDates["inspectionSchedule.1.last"] == "01/31/2024", "Numeric last inspection date keeps its UTC calendar day")
check(savedDates["inspectionSchedule.1.next"] == "02/29/2024", "String timestamp works for the next inspection date")
let visitWithScheduleId: [String: Any] = [
    "inspectionSchedules": [["scheduleId": 1, "status": "ACTIVE", "frequencyUnit": "MONTHLY"]]
]
let projectedDates = FPAssetTokens.schedules(asset: timestampAsset, ticketAsset: visitWithScheduleId, today: "2024-02-15")
check(projectedDates["inspectionSchedule.1.last"] == "02/15/2024", "The scheduleId alias identifies the active visit")
check(projectedDates["inspectionSchedule.1.next"] == "03/15/2024", "An active monthly visit projects the next inspection")
let scheduleTokens = ["INSPECTION_SCHEDULE": projectedDates]
check(FPAssetTokens.lookup(scheduleTokens, source: "INSPECTION_SCHEDULE", entity: "1.last") == "02/15/2024",
      "Stored short schedule token resolves the last inspection date")
check(FPAssetTokens.lookup(scheduleTokens, source: "INSPECTION_SCHEDULE", entity: "1.next") == "03/15/2024",
      "Stored short schedule token resolves the next inspection date")
let storedInspectionDate = "02/29/2024"
for (pattern, expected) in [
    ("MM/DD/YYYY", "02/29/2024"), ("DD/MM/YYYY", "29/02/2024"),
    ("MM-DD-YYYY", "02-29-2024"), ("DD-MM-YYYY", "29-02-2024"),
    ("YYYY-MM-DD", "2024-02-29"), ("DD MMM YYYY", "29 Feb 2024"),
    ("MMM DD, YYYY", "Feb 29, 2024"), ("MMMM DD, YYYY", "February 29, 2024"),
    ("MM/YYYY", "02/2024"), ("MMM YYYY", "Feb 2024"), ("MMMM YYYY", "February 2024"),
    ("YYYY", "2024"), ("MMM", "Feb"), ("MMMM", "February"), ("MM.YYYY", "02.2024")
] {
    check(FPAssetTokens.displayDate(storedInspectionDate, pattern: pattern) == expected, "Web date format \(pattern)")
}
for pattern: String? in [nil, "", "custom", "YYYY-WW", "YYYYY", "----"] {
    check(FPAssetTokens.displayDate(storedInspectionDate, pattern: pattern) == storedInspectionDate,
          "Unsupported display format falls back to the full date")
}
check(FPAssetTokens.displayDate("2024-02-29", pattern: "YYYY-WW") == storedInspectionDate,
      "A full ISO calendar date falls back to the current format")
check(FPAssetTokens.displayDate("02/30/2024", pattern: "YYYY") == "02/30/2024",
      "An invalid stored value remains visible")
print("All \(checks) assertions passed")
