import Foundation
import TDSKit

/// The data editor's cell conversion lives in the app, out of reach of the test suite, so
/// `ssms-mac --editor-check` checks it.
extension EditorCheck {

    static func runDataEditorChecks(_ check: (String, Bool, String) -> Void) {
        print("\n▸ data editor values")

        func column(_ name: String, _ type: TDSDataType, length: Int = 0) -> TDSColumn {
            TDSColumn(index: 0, name: name, typeInfo: TDSTypeInfo(dataType: type, length: length),
                      nullable: false)
        }
        let bit = column("IsActive", .bitN, length: 1)
        let float = column("Ratio", .floatN, length: 8)
        let real = column("Weight", .real, length: 4)
        let money = column("Total", .money, length: 8)
        let integer = column("Qty", .intN, length: 4)
        let binary = column("Blob", .bigVarBinary, length: 100)
        let dateTime = column("PlacedAt", .dateTimeN, length: 8)
        let smallDateTime = column("DueAt", .dateTimeN, length: 4)

        func value(_ text: String, _ column: TDSColumn) -> TDSValue? {
            try? ValueCoercion.value(from: text, column: column, wasNull: false)
        }

        // MS10: what SQL Server would store, or a refusal; never a different value.
        let bits = ["2", "-1", "0", "00", "+1", "true", "FALSE"].map { value($0, bit) }
        check("MS10 a bit takes true, false or any whole number, as SQL Server does",
              bits == [.bool(true), .bool(true), .bool(false), .bool(false), .bool(true),
                       .bool(true), .bool(false)],
              "\(bits)")

        let unreadable: [(String, TDSColumn)] = [
            ("\u{06F1}", bit), ("yes", bit), ("1.0", bit),
            ("1,5", float), ("\u{06F1}\u{06F2}", float), ("inf", float), ("0x1p3", float),
            ("1e39", real), ("1-1", money), ("1.5", integer),
            ("0xABC", binary), ("0xZZ", binary), ("POINT(1 2)", binary),
            ("2024-13-01", dateTime), ("2024-02-30", dateTime), ("04/03/2024", dateTime),
            ("2024-03-04 10:00:00.1234", dateTime), ("2024-0304", smallDateTime)
        ]
        let stored = unreadable.filter { value($0.0, $0.1) != nil }
            .map { "\($0.0) as \($0.1.sqlTypeName) -> \(value($0.0, $0.1).map { "\($0)" } ?? "")" }
        check("MS10 the data editor never stores a different value for input it cannot read",
              stored.isEmpty, stored.joined(separator: "; "))

        let readable: [TDSValue?] = [value("0xABcd", binary), value("0x", binary),
                                     value("-2.25", money), value("1e3", float),
                                     value("42", integer)]
        check("MS10 input that can be read keeps its value",
              readable == [.binary([0xAB, 0xCD]), .binary([]),
                           .decimal(TDSDecimal(digits: "225", scale: 2, isNegative: true)),
                           .double(1000), .int(42)],
              "\(readable)")

        // A login whose language is British reads 2024-03-04 10:00 as the 3rd of April;
        // nobody reads 2024-03-04T10:00:00 as anything but the 4th of March.
        let dates = [value("2024-03-04 10:00:00.123", dateTime), value("2024-03-04", dateTime),
                     value("20240304 9:05", smallDateTime), value("2024-02-29T23:59:59", dateTime)]
        check("MS10 datetime and smalldatetime edits go out in the language-neutral T form",
              dates == [.string("2024-03-04T10:00:00.123"), .string("2024-03-04T00:00:00"),
                        .string("2024-03-04T09:05:00"), .string("2024-02-29T23:59:59")],
              "\(dates)")

        // DS10: Settings ▸ "Rows loaded by the data editor" is the number of rows loaded.
        check("DS10 the data editor loads as many rows as the setting asks for, at least one",
              DataEditorSheet.rowLimit(setting: 1000) == 1000
                  && DataEditorSheet.rowLimit(setting: 0) == 1,
              "1000 -> \(DataEditorSheet.rowLimit(setting: 1000)), "
                  + "0 -> \(DataEditorSheet.rowLimit(setting: 0))")
    }
}
