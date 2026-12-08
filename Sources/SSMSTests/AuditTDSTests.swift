import Foundation
import NIOCore
import NIOEmbedded
import TDSKit
import SQLServerKit

/// December 2026 audit of the driver and the query path. Every check asserts the correct
/// behaviour, so each one fails on the code it was written against.
func runAuditTDSTests(_ t: TestRunner) {
    t.suite("audit tds") {

        // MARK: Helpers

        func ucs2(_ text: String) -> [UInt8] {
            var out: [UInt8] = []
            for unit in text.utf16 {
                out.append(UInt8(unit & 0xFF))
                out.append(UInt8(unit >> 8))
            }
            return out
        }
        func bVarchar(_ text: String) -> [UInt8] {
            var out: [UInt8] = [UInt8(text.utf16.count)]
            out += ucs2(text)
            return out
        }
        func usVarchar(_ text: String) -> [UInt8] {
            let count: Int = text.utf16.count
            var out: [UInt8] = [UInt8(count & 0xFF), UInt8(count >> 8)]
            out += ucs2(text)
            return out
        }
        func le(_ value: UInt64, _ count: Int) -> [UInt8] {
            (0..<count).map { UInt8((value >> (8 * UInt64($0))) & 0xFF) }
        }
        func doneToken(count: UInt64) -> [UInt8] {
            var out: [UInt8] = [0xFD, 0x10, 0x00, 0xC1, 0x00]   // DONE, DONE_COUNT, SELECT
            out += le(count, 8)
            return out
        }
        /// Parses whatever the buffer holds, the way TDSConnectionHandler does per packet.
        func parseAvailable(_ parser: inout TDSTokenStreamParser,
                            _ buffer: inout ByteBuffer) -> (error: String?, tokens: [TDSToken]) {
            var tokens: [TDSToken] = []
            do {
                try parser.parse(&buffer) { token in tokens.append(token) }
                return (nil, tokens)
            } catch {
                return (String(describing: error), tokens)
            }
        }

        // MARK: TD1 — a UDT / typed-xml TYPE_INFO split across packets

        do {
            let assembly: String = "Microsoft.SqlServer.Types.SqlHierarchyId, Microsoft.SqlServer.Types, "
                + "Version=11.0.0.0, Culture=neutral, PublicKeyToken=89845dcd8080cc91"
            var stream: [UInt8] = [0x81, 0x01, 0x00]            // COLMETADATA, one column
            stream += [0x00, 0x00, 0x00, 0x00, 0x01, 0x00]      // UserType, Flags (nullable)
            stream += [0xF0, 0x7C, 0x03]                        // UDT, max length 892
            stream += bVarchar("master")
            stream += bVarchar("sys")
            stream += bVarchar("hierarchyid")
            let assemblyAt: Int = stream.count
            stream += usVarchar(assembly)                       // 2 + 270 bytes
            stream += bVarchar("h")                             // column name
            stream += [0xD1]                                    // ROW: PLP value 0x58 ('/1/')
            stream += le(1, 8)
            stream += le(1, 4)
            stream += [0x58]
            stream += le(0, 4)
            stream += doneToken(count: 1)
            // The first packet ends 200 bytes into the 270-byte assembly name.
            let split: Int = assemblyAt + 2 + 200

            var parser = TDSTokenStreamParser()
            var buffer = ByteBuffer()
            buffer.writeBytes(stream[0..<split])
            let first = parseAvailable(&parser, &buffer)
            let waited: Bool = first.error == nil && first.tokens.isEmpty && buffer.readerIndex == 0
            t.expect(waited,
                     "TD1: a COLMETADATA cut inside a hierarchyid column's type info waits for the next packet",
                     "error: \(first.error ?? "none"), tokens emitted: \(first.tokens.count), "
                        + "reader index: \(buffer.readerIndex)")

            var name: String = "(not reached: the first packet already went wrong)"
            var typeName: String = ""
            var value: TDSValue?
            var secondError: String?
            if waited {
                buffer.writeBytes(stream[split...])
                let second = parseAvailable(&parser, &buffer)
                secondError = second.error
                for token in second.tokens {
                    if case .columnMetadata(let columns) = token {
                        name = columns.first?.name ?? ""
                        typeName = columns.first?.typeInfo.udtTypeName ?? ""
                    }
                    if case .row(let values) = token { value = values.first }
                }
            }
            let decoded: Bool = waited && secondError == nil && name == "h" && typeName == "hierarchyid"
                && value == TDSValue.binary([0x58])
            t.expect(decoded,
                     "TD1: and once the rest arrives the column name, UDT type and row all decode",
                     "error: \(secondError ?? "none"), name: \(name), type: \(typeName), "
                        + "value: \(value.map { $0.displayString() } ?? "nil")")
        }

        do {
            let collection: String = String(repeating: "OrderDocumentSchema", count: 6)   // 114 characters
            var stream: [UInt8] = [0x81, 0x01, 0x00]
            stream += [0x00, 0x00, 0x00, 0x00, 0x01, 0x00]
            stream += [0xF1, 0x01]                              // xml, schema present
            stream += bVarchar("Shop")
            stream += bVarchar("dbo")
            let collectionAt: Int = stream.count
            stream += usVarchar(collection)                     // 2 + 228 bytes
            stream += bVarchar("doc")
            stream += doneToken(count: 0)
            let split: Int = collectionAt + 2 + 200

            var parser = TDSTokenStreamParser()
            var buffer = ByteBuffer()
            buffer.writeBytes(stream[0..<split])
            let first = parseAvailable(&parser, &buffer)
            t.expect(first.error == nil && first.tokens.isEmpty && buffer.readerIndex == 0,
                     "TD1: a COLMETADATA cut inside a typed xml column's schema collection waits too",
                     "error: \(first.error ?? "none"), tokens emitted: \(first.tokens.count), "
                        + "reader index: \(buffer.readerIndex)")
        }

        // MARK: TD2 — sql_variant property bytes split across packets

        do {
            var meta: [UInt8] = [0x81, 0x01, 0x00]
            meta += [0x00, 0x00, 0x00, 0x00, 0x01, 0x00]
            meta += [0x62]                                      // sql_variant
            meta += le(8016, 4)
            meta += bVarchar("v")
            var row: [UInt8] = [0xD1]
            row += le(13, 4)                                    // 2 + 7 property bytes + 4 value bytes
            row += [0xE7, 0x07]                                 // base type nvarchar, 7 property bytes
            row += [0x09, 0x04, 0xD0, 0x00, 0x34]               // SQL_Latin1_General_CP1_CI_AS
            row += le(4, 2)                                     // max length
            row += ucs2("ab")
            var stream: [UInt8] = meta
            stream += row
            stream += doneToken(count: 1)
            // The first packet ends after 4 of the 7 property bytes.
            let split: Int = meta.count + 11

            var parser = TDSTokenStreamParser()
            var buffer = ByteBuffer()
            buffer.writeBytes(stream[0..<split])
            let first = parseAvailable(&parser, &buffer)
            var rows: [[TDSValue]] = []
            for token in first.tokens {
                if case .row(let values) = token { rows.append(values) }
            }
            let waited: Bool = first.error == nil && rows.isEmpty && buffer.readerIndex == meta.count
            t.expect(waited,
                     "TD2: a sql_variant row cut inside its property bytes waits for the next packet",
                     "error: \(first.error ?? "none"), rows: \(rows.map { $0.map { $0.displayString() } }), "
                        + "reader index: \(buffer.readerIndex), the row starts at \(meta.count)")

            var secondError: String?
            if waited {
                buffer.writeBytes(stream[split...])
                let second = parseAvailable(&parser, &buffer)
                secondError = second.error
                for token in second.tokens {
                    if case .row(let values) = token { rows.append(values) }
                }
            }
            let decoded: Bool = waited && secondError == nil && rows.count == 1
                && rows.first?.first == TDSValue.string("ab")
            t.expect(decoded,
                     "TD2: and the row decodes to N'ab' once the rest arrives",
                     "error: \(secondError ?? "none"), rows: \(rows.map { $0.map { $0.displayString() } })")
        }

        // MARK: TD3 — Dari and Uighur collations are code page 1256

        t.equal(TDSCollation.codePage(forLCID: 0x048C), 1256, "TD3: Dari (LCID 0x048C) uses code page 1256")
        t.equal(TDSCollation.codePage(forLCID: 0x0480), 1256, "TD3: Uighur (LCID 0x0480) uses code page 1256")
        let dari = TDSTypeInfo(dataType: .bigVarChar, length: 20,
                               collation: TDSCollation(raw: 0x10D0_048C, sortId: 0))   // Dari_100_CI_AS
        t.equal(TDSValueDecoder.decodeBytes([0xD3, 0xE1, 0xC7, 0xE3], info: dari), TDSValue.string("سلام"),
                "TD3: varchar under Dari_100_CI_AS decodes as Persian text, not ÓáÇã")

        // Every LCID (hex) and SQL sort order a COLLATION can carry, with the code page the
        // server itself reports for it: fn_helpcollations() with COLLATIONPROPERTY(name,
        // 'LCID' / 'CodePage') on SQL Server 2022, the sort order from each SQL collation's
        // description. Unicode-only collations (code page 0) hold no varchar data.
        let windowsCodePages: String = """
            401:1256 404:950 405:1250 406:1252 408:1253 409:1252 40A:1252 40B:1252 40C:1252 40D:1255
            40E:1250 40F:1252 411:932 412:949 414:1252 415:1250 417:1252 418:1250 419:1251 41A:1250
            41B:1250 41C:1250 41E:874 41F:1254 420:1256 422:1251 424:1250 425:1257 426:1257 427:1257
            429:1256 42A:1258 42C:1254 42E:1252 42F:1251 43B:1252 43F:1251 442:1250 443:1254 444:1251
            452:1252 462:1252 46D:1251 47A:1252 47C:1252 47E:1252 480:1256 483:1252 485:1251 48C:1256
            804:936 81A:1250 82C:1251 83B:1252 85F:1252 C04:950 C0A:1252 C1A:1251 1404:950 141A:1250
            201A:1251 10407:1252 1040E:1250 10411:932 10437:1252 20804:936 21404:950 30404:950 40411:932
            """
        let sqlSortOrders: String = """
            30:409:437 31:409:437 32:409:437 33:409:437 34:409:437 40:409:850 41:409:850 42:409:850
            43:409:850 44:409:850 49:409:850 51:409:1252 52:409:1252 53:409:1252 54:409:1252 55:409:850
            56:409:850 57:409:850 58:40B:850 59:40B:850 60:40B:850 61:409:850 81:409:1250 82:409:1250
            83:405:1250 84:405:1250 85:40E:1250 86:40E:1250 87:415:1250 88:415:1250 89:418:1250 90:418:1250
            91:41A:1250 92:41A:1250 93:41B:1250 94:41B:1250 95:424:1250 96:424:1250 105:409:1251 106:409:1251
            107:422:1251 108:422:1251 113:409:1253 114:409:1253 120:409:1253 122:409:1253 124:409:1253
            129:41F:1254 130:41F:1254 137:409:1255 138:409:1255 145:409:1256 146:409:1256 153:409:1257
            154:409:1257 155:425:1257 156:425:1257 157:426:1257 158:426:1257 159:427:1257 160:427:1257
            183:406:1252 184:40B:1252 185:40B:1252 186:40F:1252 210:409:1252 211:10407:1252 212:406:1252
            213:40B:1252 214:409:1252 215:C0A:1252 216:409:1252 217:40C:1252 218:406:1252 219:10407:1252
            """
        func codePageMismatches(_ table: String, sortOrder: Bool) -> (checked: Int, wrong: [String]) {
            var checked: Int = 0
            var wrong: [String] = []
            for entry in table.split(whereSeparator: { $0 == " " || $0 == "\n" }) {
                let fields = entry.split(separator: ":").map(String.init)
                let sortId: UInt8? = sortOrder ? UInt8(fields[0]) : 0
                guard fields.count == (sortOrder ? 3 : 2), let sortId,
                      let lcid = UInt32(fields[fields.count - 2], radix: 16),
                      let want = UInt32(fields[fields.count - 1]) else {
                    wrong.append("unreadable \(entry)")
                    continue
                }
                checked += 1
                let got: UInt32 = TDSCollation(raw: lcid, sortId: sortId).codePage
                if got != want { wrong.append("\(entry) decodes as \(got)") }
            }
            return (checked, wrong)
        }
        let windowsCheck = codePageMismatches(windowsCodePages, sortOrder: false)
        t.expect(windowsCheck.checked == 69 && windowsCheck.wrong.isEmpty,
                 "TD3: every Windows collation's LCID decodes varchar with the code page the server uses",
                 "checked \(windowsCheck.checked): \(windowsCheck.wrong.joined(separator: ", "))")
        let sortOrderCheck = codePageMismatches(sqlSortOrders, sortOrder: true)
        t.expect(sortOrderCheck.checked == 75 && sortOrderCheck.wrong.isEmpty,
                 "TD3: every SQL collation's sort order decodes varchar with the code page the server uses",
                 "checked \(sortOrderCheck.checked): \(sortOrderCheck.wrong.joined(separator: ", "))")

        // MARK: TD5 — the SET block must put ROWCOUNT and LOCK_TIMEOUT back

        let defaults = QuerySetOptions()        // rowCountLimit 0, lockTimeoutMilliseconds -1
        t.expect(defaults.script.contains("SET ROWCOUNT 0;"),
                 "TD5: with no row limit the SET block still resets ROWCOUNT to 0", defaults.script)
        t.expect(defaults.script.contains("SET LOCK_TIMEOUT -1;"),
                 "TD5: with no lock timeout the SET block still resets LOCK_TIMEOUT to -1", defaults.script)

        // MARK: TD6 — statements nested in IF/ELSE and in an EXECuted procedure

        let nestedPlan = """
        <ShowPlanXML xmlns="http://schemas.microsoft.com/sqlserver/2004/07/showplan">
          <BatchSequence><Batch><Statements>
            <StmtCond StatementText="IF EXISTS (SELECT 1 FROM dbo.Orders)" StatementType="COND WITH QUERY"
                      StatementSubTreeCost="0.0033" StatementEstRows="1">
              <Condition>
                <QueryPlan>
                  <RelOp NodeId="0" PhysicalOp="Nested Loops" LogicalOp="Left Semi Join"
                         EstimateRows="1" EstimateIO="0" EstimateCPU="0.0000042"
                         EstimatedTotalSubtreeCost="0.0033" AvgRowSize="9">
                    <NestedLoops Optimized="false">
                      <RelOp NodeId="1" PhysicalOp="Index Scan" LogicalOp="Index Scan"
                             EstimateRows="1" EstimateIO="0.003" EstimateCPU="0.0001"
                             EstimatedTotalSubtreeCost="0.0032" AvgRowSize="9">
                        <IndexScan>
                          <Object Database="[Shop]" Schema="[dbo]" Table="[Orders]" Index="[IX_Orders_Date]"/>
                        </IndexScan>
                      </RelOp>
                    </NestedLoops>
                  </RelOp>
                </QueryPlan>
              </Condition>
              <Then>
                <Statements>
                  <StmtSimple StatementText="SELECT * FROM dbo.Orders" StatementType="SELECT"
                              StatementSubTreeCost="0.5" StatementEstRows="100">
                    <QueryPlan>
                      <RelOp NodeId="2" PhysicalOp="Clustered Index Scan" LogicalOp="Clustered Index Scan"
                             EstimateRows="100" EstimateIO="0.4" EstimateCPU="0.1"
                             EstimatedTotalSubtreeCost="0.5" AvgRowSize="40">
                        <IndexScan>
                          <Object Database="[Shop]" Schema="[dbo]" Table="[Orders]" Index="[PK_Orders]"/>
                        </IndexScan>
                      </RelOp>
                    </QueryPlan>
                  </StmtSimple>
                </Statements>
              </Then>
            </StmtCond>
            <StmtSimple StatementText="EXEC dbo.GetOrders @CustomerId = 7" StatementType="EXECUTE PROC"
                        StatementSubTreeCost="0.2" StatementEstRows="10">
              <StoredProc ProcName="[Shop].[dbo].[GetOrders]">
                <Statements>
                  <StmtSimple StatementText="SELECT OrderId FROM dbo.Orders WHERE CustomerId = @CustomerId"
                              StatementType="SELECT" StatementSubTreeCost="0.2" StatementEstRows="10">
                    <QueryPlan>
                      <RelOp NodeId="0" PhysicalOp="Index Seek" LogicalOp="Index Seek"
                             EstimateRows="10" EstimateIO="0.003" EstimateCPU="0.0002"
                             EstimatedTotalSubtreeCost="0.2" AvgRowSize="11">
                        <IndexScan>
                          <Object Database="[Shop]" Schema="[dbo]" Table="[Orders]" Index="[IX_Orders_Customer]"/>
                        </IndexScan>
                      </RelOp>
                    </QueryPlan>
                  </StmtSimple>
                </Statements>
              </StoredProc>
            </StmtSimple>
          </Statements></Batch></BatchSequence>
        </ShowPlanXML>
        """
        let statements: [PlanStatement] = ShowplanParser.parse(nestedPlan)
        let listed: String = statements.map { "\($0.statementText) → \($0.root?.physicalOp ?? "no tree")" }
            .joined(separator: " | ")
        let thenBranch = statements.first { $0.statementText == "SELECT * FROM dbo.Orders" }
        t.expect(thenBranch?.root?.physicalOp == "Clustered Index Scan",
                 "TD6: the query inside IF … THEN is listed with its operator tree", listed)
        let procedureBody = statements.first { $0.statementText.hasPrefix("SELECT OrderId FROM dbo.Orders") }
        t.expect(procedureBody?.root?.physicalOp == "Index Seek",
                 "TD6: the query inside an EXECuted procedure is listed with its operator tree", listed)
        let condition = statements.first { $0.statementText.hasPrefix("IF EXISTS") }
        t.expect(condition?.root?.physicalOp == "Nested Loops",
                 "TD6: the IF statement keeps the plan of its condition", listed)

        // MARK: TD7 — host\instance,port must use the port it was given

        do {
            let profile = ConnectionProfile(server: "sqlbox\\SQLEXPRESS,1444", username: "sa")
            let configuration = try profile.makeConfiguration(password: "secret", accessToken: nil)
            t.expect(configuration.port == 1444 && !configuration.resolvesPortThroughBrowser,
                     "TD7: host\\instance,port connects to that port without asking the SQL Browser",
                     "port \(configuration.port), asks the Browser: \(configuration.resolvesPortThroughBrowser)")
            let named = try ConnectionProfile(server: "sqlbox\\SQLEXPRESS", username: "sa")
                .makeConfiguration(password: "secret", accessToken: nil)
            t.expect(named.resolvesPortThroughBrowser,
                     "TD7: host\\instance with no port still asks the SQL Browser", "port \(named.port)")
            let plain = try ConnectionProfile(server: "sqlbox,1444", username: "sa")
                .makeConfiguration(password: "secret", accessToken: nil)
            t.expect(!plain.resolvesPortThroughBrowser, "TD7: a server without an instance never asks the SQL Browser")
        } catch {
            t.expect(false, "TD7: host\\instance,port builds a configuration", "\(error)")
        }

        // MARK: TD8 — template placeholders stop at a CRLF line break

        let lfScript: String = "SELECT CASE WHEN a <b THEN 1 ELSE 0 END, c\nFROM t WHERE d > 0"
        let crlfScript: String = lfScript.replacingOccurrences(of: "\n", with: "\r\n")
        let crlfParameters: [TemplateParameter] = SQLTemplates.parameters(in: crlfScript)
        t.equal(crlfParameters.count, SQLTemplates.parameters(in: lfScript).count,
                "TD8: a CRLF line break ends a placeholder candidate exactly like LF does")
        t.equal(SQLTemplates.substitute(crlfScript, with: crlfParameters), crlfScript,
                "TD8: substituting a CRLF script that has no placeholders leaves it unchanged")

        // DS2, from the dialogs audit, is the same scan: OK with the defaults deleted code.
        let stockScript: String = "SELECT IIF(qty < limit, 1, 0) AS low\r\nFROM dbo.Stock\r\nWHERE qty > 0;"
        let stockParameters: [TemplateParameter] = SQLTemplates.parameters(in: stockScript)
        t.expect(stockParameters.isEmpty && SQLTemplates.substitute(stockScript, with: stockParameters) == stockScript,
                 "DS2: Specify Template Values leaves a CRLF script with no placeholders unchanged",
                 "parameters: \(stockParameters.map(\.name))")
        let templated: [TemplateParameter] = SQLTemplates.parameters(
            in: "SELECT TOP (<rows, int, 10>) *\r\nFROM <table, sysname, dbo.Stock>;\r\n")
        t.equal(templated.map(\.name), ["rows", "table"],
                "TD8: placeholders in a CRLF script are still found, one per line")

        // MARK: TD4 — a failed TLS handshake is reported at once

        do {
            var completions: Int = 0
            var failures: [String] = []
            let notifier = TDSHandlerTesting.tlsCompletionNotifier(onComplete: { completions += 1 },
                                                                   onFailure: { failures.append("\($0)") })
            let channel = EmbeddedChannel(handler: notifier)
            // What NIOSSL does when the server's certificate is rejected.
            channel.pipeline.fireErrorCaught(TDSError.tlsFailure("CERTIFICATE_VERIFY_FAILED"))
            t.expect(failures.count == 1 && completions == 0,
                     "TD4: a TLS handshake that fails reports its error at once, not after the connect timeout",
                     "failures: \(failures), completions: \(completions)")
            channel.pipeline.fireChannelInactive()
            t.equal(failures.count, 1, "TD4: the failure is reported once")
            _ = try? channel.finish()
        }
        do {
            var failures: [String] = []
            let notifier = TDSHandlerTesting.tlsCompletionNotifier(onComplete: {},
                                                                   onFailure: { failures.append("\($0)") })
            let channel = EmbeddedChannel(handler: notifier)
            channel.pipeline.fireChannelInactive()
            t.expect(failures.count == 1 && failures[0].contains("during the TLS handshake"),
                     "TD4: a server that hangs up during the handshake ends it at once", "\(failures)")
            _ = try? channel.finish()
        }

        // MARK: TD10 — a late ATTENTION's acknowledgment ends the cancelled request

        do {
            final class Outcome {
                var events: [String] = []
                var result: String?
            }
            let probe = TDSHandlerTesting.requestHandler()
            let channel = EmbeddedChannel(handler: probe.handler)
            var promises: [EventLoopPromise<Void>] = []
            func begin() -> Outcome {
                let outcome = Outcome()
                let promise = channel.eventLoop.makePromise(of: Void.self)
                promises.append(promise)
                promise.futureResult.assumeIsolated().whenComplete { result in
                    switch result {
                    case .success: outcome.result = "succeeded"
                    case .failure(let error): outcome.result = "\(error)"
                    }
                }
                probe.begin({ event in
                    if case .done(let info) = event {
                        outcome.events.append(info.status.contains(.attention) ? "attention" : "done \(info.rowCount)")
                    }
                }, promise)
                return outcome
            }
            func response(_ bytes: [UInt8]) -> TDSPacket {
                TDSPacket(type: .tabularResult, status: .endOfMessage, payload: ByteBuffer(bytes: bytes))
            }
            let acknowledgment: [UInt8] = [0xFD, 0x20, 0x00, 0x00, 0x00] + le(0, 8)   // DONE, DONE_ATTN
            let attention = TDSMessage(type: .attention, payload: ByteBuffer())   // what cancel() writes

            do {
                // Cancel pressed (twice: the execution timeout and the button) as the
                // response finishes. It ends before the server sees the ATTENTION,
                // whose acknowledgment then comes as a message of its own.
                let cancelled = begin()
                try channel.writeOutbound(attention)
                try channel.writeOutbound(attention)
                var attentionsSent: Int = 0
                while try channel.readOutbound(as: TDSMessage.self) != nil { attentionsSent += 1 }
                t.equal(attentionsSent, 1, "TD10: a second Cancel of the same request sends no second ATTENTION")
                try channel.writeInbound(response(doneToken(count: 1)))
                t.expect(cancelled.result == nil,
                         "TD10: a response that ends before its ATTENTION is acknowledged does not end the request",
                         cancelled.result ?? "")
                // TDSConnection starts the next request as soon as the last one is over,
                // which is where a stray acknowledgment used to land.
                var next: Outcome? = cancelled.result == nil ? nil : begin()
                try channel.writeInbound(response(acknowledgment))
                t.expect(cancelled.result == "succeeded" && cancelled.events == ["done 1", "attention"],
                         "TD10: the acknowledgment, arriving on its own, ends the cancelled request",
                         "\(cancelled.result ?? "still waiting"), events: \(cancelled.events)")
                if next == nil { next = begin() }
                try channel.writeInbound(response(doneToken(count: 7)))
                t.expect(next?.result == "succeeded" && next?.events == ["done 7"],
                         "TD10: the request after a cancelled one gets its own response, not the acknowledgment",
                         "\(next?.result ?? "still waiting"), events: \(next?.events ?? [])")

                // The usual case: the server sees the ATTENTION while the request runs and
                // acknowledges it at the end of the same response.
                let stopped = begin()
                try channel.writeOutbound(attention)
                _ = try channel.readOutbound(as: TDSMessage.self)
                try channel.writeInbound(response(acknowledgment))
                t.expect(stopped.result == "succeeded" && stopped.events == ["attention"],
                         "TD10: an ATTENTION acknowledged inside its response ends the request there",
                         "\(stopped.result ?? "still waiting"), events: \(stopped.events)")

                // MS-TDS puts DONE_ATTN on DONE; one carried by a DONEPROC still counts.
                let viaProcedure = begin()
                try channel.writeOutbound(attention)
                _ = try channel.readOutbound(as: TDSMessage.self)
                try channel.writeInbound(response(doneToken(count: 0)))
                try channel.writeInbound(response([0xFE, 0x20, 0x00, 0x00, 0x00] + le(0, 8)))
                t.expect(viaProcedure.result == "succeeded",
                         "TD10: an acknowledgment carried by a DONEPROC ends the cancelled request too",
                         viaProcedure.result ?? "still waiting")

                // A server that never acknowledges fails the request rather than hanging it.
                let unanswered = begin()
                try channel.writeOutbound(attention)
                _ = try channel.readOutbound(as: TDSMessage.self)
                try channel.writeInbound(response(doneToken(count: 0)))
                channel.embeddedEventLoop.advanceTime(by: .seconds(31))
                t.expect(unanswered.result?.contains("did not acknowledge") == true,
                         "TD10: a server that never acknowledges the ATTENTION fails the request",
                         unanswered.result ?? "still waiting")
            } catch {
                t.expect(false, "TD10: the request handler runs on an EmbeddedChannel", "\(error)")
            }
            // NIO traps on a promise that is never completed in debug builds.
            for promise in promises { promise.fail(TDSError.cancelled) }
            _ = try? channel.finish()
        }

        // MARK: TD11 — varchar in a single-byte code page decodes as SQL Server reads it

        // What SQL Server 2022 makes of every byte 0x80-0xFF in the ten single-byte code pages
        // its Windows collations use: each byte stored, through binary, in a varchar column of
        // Thai_CI_AS, Czech_CI_AS, Cyrillic_General_CI_AS, Latin1_General_CI_AS, Greek_CI_AS,
        // Turkish_CI_AS, Hebrew_CI_AS, Persian_100_CI_AI, Estonian_CI_AS or Vietnamese_CI_AS,
        // then read back with UNICODE(CONVERT(nvarchar(1), column)). A byte the code page leaves
        // undefined comes back as the C1 control of the same value (0x80-0x9F) or as a
        // private-use character (above 0x9F). Foundation refuses all of those, and 1256's eight
        // Persian and Urdu letters and 1255's 0xCA too, and one refused byte sent the whole
        // value through Windows-1252 or ISO-8859-1.
        let measuredUpperHalves: [(codePage: UInt32, table: String)] = [
            (874, """
                20AC 0081 0082 0083 0084 2026 0086 0087 0088 0089 008A 008B 008C 008D 008E 008F
                0090 2018 2019 201C 201D 2022 2013 2014 0098 0099 009A 009B 009C 009D 009E 009F
                00A0 0E01 0E02 0E03 0E04 0E05 0E06 0E07 0E08 0E09 0E0A 0E0B 0E0C 0E0D 0E0E 0E0F
                0E10 0E11 0E12 0E13 0E14 0E15 0E16 0E17 0E18 0E19 0E1A 0E1B 0E1C 0E1D 0E1E 0E1F
                0E20 0E21 0E22 0E23 0E24 0E25 0E26 0E27 0E28 0E29 0E2A 0E2B 0E2C 0E2D 0E2E 0E2F
                0E30 0E31 0E32 0E33 0E34 0E35 0E36 0E37 0E38 0E39 0E3A F8C1 F8C2 F8C3 F8C4 0E3F
                0E40 0E41 0E42 0E43 0E44 0E45 0E46 0E47 0E48 0E49 0E4A 0E4B 0E4C 0E4D 0E4E 0E4F
                0E50 0E51 0E52 0E53 0E54 0E55 0E56 0E57 0E58 0E59 0E5A 0E5B F8C5 F8C6 F8C7 F8C8
                """),
            (1250, """
                20AC 0081 201A 0083 201E 2026 2020 2021 0088 2030 0160 2039 015A 0164 017D 0179
                0090 2018 2019 201C 201D 2022 2013 2014 0098 2122 0161 203A 015B 0165 017E 017A
                00A0 02C7 02D8 0141 00A4 0104 00A6 00A7 00A8 00A9 015E 00AB 00AC 00AD 00AE 017B
                00B0 00B1 02DB 0142 00B4 00B5 00B6 00B7 00B8 0105 015F 00BB 013D 02DD 013E 017C
                0154 00C1 00C2 0102 00C4 0139 0106 00C7 010C 00C9 0118 00CB 011A 00CD 00CE 010E
                0110 0143 0147 00D3 00D4 0150 00D6 00D7 0158 016E 00DA 0170 00DC 00DD 0162 00DF
                0155 00E1 00E2 0103 00E4 013A 0107 00E7 010D 00E9 0119 00EB 011B 00ED 00EE 010F
                0111 0144 0148 00F3 00F4 0151 00F6 00F7 0159 016F 00FA 0171 00FC 00FD 0163 02D9
                """),
            (1251, """
                0402 0403 201A 0453 201E 2026 2020 2021 20AC 2030 0409 2039 040A 040C 040B 040F
                0452 2018 2019 201C 201D 2022 2013 2014 0098 2122 0459 203A 045A 045C 045B 045F
                00A0 040E 045E 0408 00A4 0490 00A6 00A7 0401 00A9 0404 00AB 00AC 00AD 00AE 0407
                00B0 00B1 0406 0456 0491 00B5 00B6 00B7 0451 2116 0454 00BB 0458 0405 0455 0457
                0410 0411 0412 0413 0414 0415 0416 0417 0418 0419 041A 041B 041C 041D 041E 041F
                0420 0421 0422 0423 0424 0425 0426 0427 0428 0429 042A 042B 042C 042D 042E 042F
                0430 0431 0432 0433 0434 0435 0436 0437 0438 0439 043A 043B 043C 043D 043E 043F
                0440 0441 0442 0443 0444 0445 0446 0447 0448 0449 044A 044B 044C 044D 044E 044F
                """),
            (1252, """
                20AC 0081 201A 0192 201E 2026 2020 2021 02C6 2030 0160 2039 0152 008D 017D 008F
                0090 2018 2019 201C 201D 2022 2013 2014 02DC 2122 0161 203A 0153 009D 017E 0178
                00A0 00A1 00A2 00A3 00A4 00A5 00A6 00A7 00A8 00A9 00AA 00AB 00AC 00AD 00AE 00AF
                00B0 00B1 00B2 00B3 00B4 00B5 00B6 00B7 00B8 00B9 00BA 00BB 00BC 00BD 00BE 00BF
                00C0 00C1 00C2 00C3 00C4 00C5 00C6 00C7 00C8 00C9 00CA 00CB 00CC 00CD 00CE 00CF
                00D0 00D1 00D2 00D3 00D4 00D5 00D6 00D7 00D8 00D9 00DA 00DB 00DC 00DD 00DE 00DF
                00E0 00E1 00E2 00E3 00E4 00E5 00E6 00E7 00E8 00E9 00EA 00EB 00EC 00ED 00EE 00EF
                00F0 00F1 00F2 00F3 00F4 00F5 00F6 00F7 00F8 00F9 00FA 00FB 00FC 00FD 00FE 00FF
                """),
            (1253, """
                20AC 0081 201A 0192 201E 2026 2020 2021 0088 2030 008A 2039 008C 008D 008E 008F
                0090 2018 2019 201C 201D 2022 2013 2014 0098 2122 009A 203A 009C 009D 009E 009F
                00A0 0385 0386 00A3 00A4 00A5 00A6 00A7 00A8 00A9 F8F9 00AB 00AC 00AD 00AE 2015
                00B0 00B1 00B2 00B3 0384 00B5 00B6 00B7 0388 0389 038A 00BB 038C 00BD 038E 038F
                0390 0391 0392 0393 0394 0395 0396 0397 0398 0399 039A 039B 039C 039D 039E 039F
                03A0 03A1 F8FA 03A3 03A4 03A5 03A6 03A7 03A8 03A9 03AA 03AB 03AC 03AD 03AE 03AF
                03B0 03B1 03B2 03B3 03B4 03B5 03B6 03B7 03B8 03B9 03BA 03BB 03BC 03BD 03BE 03BF
                03C0 03C1 03C2 03C3 03C4 03C5 03C6 03C7 03C8 03C9 03CA 03CB 03CC 03CD 03CE F8FB
                """),
            (1254, """
                20AC 0081 201A 0192 201E 2026 2020 2021 02C6 2030 0160 2039 0152 008D 008E 008F
                0090 2018 2019 201C 201D 2022 2013 2014 02DC 2122 0161 203A 0153 009D 009E 0178
                00A0 00A1 00A2 00A3 00A4 00A5 00A6 00A7 00A8 00A9 00AA 00AB 00AC 00AD 00AE 00AF
                00B0 00B1 00B2 00B3 00B4 00B5 00B6 00B7 00B8 00B9 00BA 00BB 00BC 00BD 00BE 00BF
                00C0 00C1 00C2 00C3 00C4 00C5 00C6 00C7 00C8 00C9 00CA 00CB 00CC 00CD 00CE 00CF
                011E 00D1 00D2 00D3 00D4 00D5 00D6 00D7 00D8 00D9 00DA 00DB 00DC 0130 015E 00DF
                00E0 00E1 00E2 00E3 00E4 00E5 00E6 00E7 00E8 00E9 00EA 00EB 00EC 00ED 00EE 00EF
                011F 00F1 00F2 00F3 00F4 00F5 00F6 00F7 00F8 00F9 00FA 00FB 00FC 0131 015F 00FF
                """),
            (1255, """
                20AC 0081 201A 0192 201E 2026 2020 2021 02C6 2030 008A 2039 008C 008D 008E 008F
                0090 2018 2019 201C 201D 2022 2013 2014 02DC 2122 009A 203A 009C 009D 009E 009F
                00A0 00A1 00A2 00A3 20AA 00A5 00A6 00A7 00A8 00A9 00D7 00AB 00AC 00AD 00AE 00AF
                00B0 00B1 00B2 00B3 00B4 00B5 00B6 00B7 00B8 00B9 00F7 00BB 00BC 00BD 00BE 00BF
                05B0 05B1 05B2 05B3 05B4 05B5 05B6 05B7 05B8 05B9 05BA 05BB 05BC 05BD 05BE 05BF
                05C0 05C1 05C2 05C3 05F0 05F1 05F2 05F3 05F4 F88D F88E F88F F890 F891 F892 F893
                05D0 05D1 05D2 05D3 05D4 05D5 05D6 05D7 05D8 05D9 05DA 05DB 05DC 05DD 05DE 05DF
                05E0 05E1 05E2 05E3 05E4 05E5 05E6 05E7 05E8 05E9 05EA F894 F895 200E 200F F896
                """),
            (1256, """
                20AC 067E 201A 0192 201E 2026 2020 2021 02C6 2030 0679 2039 0152 0686 0698 0688
                06AF 2018 2019 201C 201D 2022 2013 2014 06A9 2122 0691 203A 0153 200C 200D 06BA
                00A0 060C 00A2 00A3 00A4 00A5 00A6 00A7 00A8 00A9 06BE 00AB 00AC 00AD 00AE 00AF
                00B0 00B1 00B2 00B3 00B4 00B5 00B6 00B7 00B8 00B9 061B 00BB 00BC 00BD 00BE 061F
                06C1 0621 0622 0623 0624 0625 0626 0627 0628 0629 062A 062B 062C 062D 062E 062F
                0630 0631 0632 0633 0634 0635 0636 00D7 0637 0638 0639 063A 0640 0641 0642 0643
                00E0 0644 00E2 0645 0646 0647 0648 00E7 00E8 00E9 00EA 00EB 0649 064A 00EE 00EF
                064B 064C 064D 064E 00F4 064F 0650 00F7 0651 00F9 0652 00FB 00FC 200E 200F 06D2
                """),
            (1257, """
                20AC 0081 201A 0083 201E 2026 2020 2021 0088 2030 008A 2039 008C 00A8 02C7 00B8
                0090 2018 2019 201C 201D 2022 2013 2014 0098 2122 009A 203A 009C 00AF 02DB 009F
                00A0 F8FC 00A2 00A3 00A4 F8FD 00A6 00A7 00D8 00A9 0156 00AB 00AC 00AD 00AE 00C6
                00B0 00B1 00B2 00B3 00B4 00B5 00B6 00B7 00F8 00B9 0157 00BB 00BC 00BD 00BE 00E6
                0104 012E 0100 0106 00C4 00C5 0118 0112 010C 00C9 0179 0116 0122 0136 012A 013B
                0160 0143 0145 00D3 014C 00D5 00D6 00D7 0172 0141 015A 016A 00DC 017B 017D 00DF
                0105 012F 0101 0107 00E4 00E5 0119 0113 010D 00E9 017A 0117 0123 0137 012B 013C
                0161 0144 0146 00F3 014D 00F5 00F6 00F7 0173 0142 015B 016B 00FC 017C 017E 02D9
                """),
            (1258, """
                20AC 0081 201A 0192 201E 2026 2020 2021 02C6 2030 008A 2039 0152 008D 008E 008F
                0090 2018 2019 201C 201D 2022 2013 2014 02DC 2122 009A 203A 0153 009D 009E 0178
                00A0 00A1 00A2 00A3 00A4 00A5 00A6 00A7 00A8 00A9 00AA 00AB 00AC 00AD 00AE 00AF
                00B0 00B1 00B2 00B3 00B4 00B5 00B6 00B7 00B8 00B9 00BA 00BB 00BC 00BD 00BE 00BF
                00C0 00C1 00C2 0102 00C4 00C5 00C6 00C7 00C8 00C9 00CA 00CB 0300 00CD 00CE 00CF
                0110 00D1 0309 00D3 00D4 01A0 00D6 00D7 00D8 00D9 00DA 00DB 00DC 01AF 0303 00DF
                00E0 00E1 00E2 0103 00E4 00E5 00E6 00E7 00E8 00E9 00EA 00EB 0301 00ED 00EE 00EF
                0111 00F1 0323 00F3 00F4 01A1 00F6 00F7 00F8 00F9 00FA 00FB 00FC 01B0 20AB 00FF
                """),
        ]
        func scalarValues(_ text: String) -> [UInt32] { text.unicodeScalars.map(\.value) }
        func hexScalars(_ text: String) -> String {
            text.unicodeScalars.map { String(format: "%04X", $0.value) }.joined(separator: " ")
        }

        // As a Persian_100_CI_AI varchar column stores N'کتاب یک گام', and کتاب‌ها می‌خواهم with
        // its two zero-width non-joiners: ک is 0x98, گ 0x90, ZWNJ 0x9D. Code page 1256 has no
        // ی (U+06CC), so SQL Server stores ي (0xED, U+064A) for it, and reads that back.
        let ketabYekGam: [UInt8] = [0x98, 0xCA, 0xC7, 0xC8, 0x20, 0xED, 0x98, 0x20, 0x90, 0xC7, 0xE3]
        let ketabYekGamText: String = "\u{06A9}\u{062A}\u{0627}\u{0628} \u{064A}\u{06A9} \u{06AF}\u{0627}\u{0645}"
        let ketabhaMikhaham: [UInt8] = [0x98, 0xCA, 0xC7, 0xC8, 0x9D, 0xE5, 0xC7, 0x20,
                                        0xE3, 0xED, 0x9D, 0xCE, 0xE6, 0xC7, 0xE5, 0xE3]
        let ketabhaMikhahamText: String = "\u{06A9}\u{062A}\u{0627}\u{0628}\u{200C}\u{0647}\u{0627} "
            + "\u{0645}\u{064A}\u{200C}\u{062E}\u{0648}\u{0627}\u{0647}\u{0645}"

        let phrase = TDSEncodings.decode(ketabYekGam, codePage: 1256)
        t.expect(scalarValues(phrase) == scalarValues(ketabYekGamText),
                 "TD11: varchar in code page 1256 holding ک (0x98) decodes as Persian, not Latin mojibake",
                 hexScalars(phrase))
        let withZWNJ = TDSEncodings.decode(ketabhaMikhaham, codePage: 1256)
        t.expect(scalarValues(withZWNJ) == scalarValues(ketabhaMikhahamText),
                 "TD11: and so does Persian with a zero-width non-joiner (0x9D) in it", hexScalars(withZWNJ))
        let persianColumn = TDSTypeInfo(dataType: .bigVarChar, length: 100,
                                        collation: TDSCollation(raw: 0x10F0_0429, sortId: 0))   // Persian_100_CI_AI
        var columnValue: String = ""
        if case .string(let text) = TDSValueDecoder.decodeBytes(ketabYekGam, info: persianColumn) { columnValue = text }
        t.expect(scalarValues(columnValue) == scalarValues(ketabYekGamText),
                 "TD11: a varchar value under Persian_100_CI_AI decodes as Persian", hexScalars(columnValue))

        // The eight letters Microsoft added to 1256 for Persian and Urdu, which Apple's table lacks.
        let addedLetters: [(byte: UInt8, letter: UInt32, name: String)] = [
            (0x8A, 0x0679, "ٹ (tteh)"), (0x8F, 0x0688, "ڈ (ddal)"), (0x98, 0x06A9, "ک (keheh)"),
            (0x9A, 0x0691, "ڑ (rreh)"), (0x9F, 0x06BA, "ں (noon ghunna)"), (0xAA, 0x06BE, "ھ (heh doachashmee)"),
            (0xC0, 0x06C1, "ہ (heh goal)"), (0xFF, 0x06D2, "ے (yeh barree)")
        ]
        for added in addedLetters {
            let decoded = TDSEncodings.decode([added.byte], codePage: 1256)
            t.expect(scalarValues(decoded) == [added.letter],
                     String(format: "TD11: 0x%02X in code page 1256 decodes as ", added.byte) + added.name,
                     hexScalars(decoded))
        }

        // The whole upper half of each code page, as one value the way a varchar column brings it.
        let upperHalf: [UInt8] = (0x80...0xFF).map { UInt8($0) }
        for (codePage, table) in measuredUpperHalves {
            let expected: [UInt32] = table.split(whereSeparator: \.isWhitespace).compactMap { UInt32($0, radix: 16) }
            let decoded = scalarValues(TDSEncodings.decode(upperHalf, codePage: codePage))
            let wrong: [String] = (0..<128).compactMap { index in
                let got: UInt32? = index < decoded.count ? decoded[index] : nil
                let want: UInt32? = index < expected.count ? expected[index] : nil
                guard got != want else { return nil }
                return String(format: "%02X:", 0x80 + index) + (got.map { String(format: "%04X", $0) } ?? "none")
                    + "/" + (want.map { String(format: "%04X", $0) } ?? "none")
            }
            t.expect(expected.count == 128 && decoded.count == 128 && wrong.isEmpty,
                     "TD11: bytes 0x80-0xFF of code page \(codePage) decode as SQL Server reads them",
                     "\(decoded.count) characters; byte:got/want " + wrong.prefix(10).joined(separator: " ")
                        + (wrong.count > 10 ? " and \(wrong.count - 10) more" : ""))
        }

        // Encoding is the same tables the other way round.
        let encoded = TDSEncodings.encode(ketabhaMikhahamText, codePage: 1256)
        t.expect(encoded == ketabhaMikhaham,
                 "TD11: Persian encodes to the code page 1256 bytes SQL Server stores for it",
                 encoded.map { String(format: "%02X", $0) }.joined(separator: " "))
        let notRoundTripping: [UInt32] = measuredUpperHalves.map(\.codePage).filter { codePage in
            TDSEncodings.encode(TDSEncodings.decode(upperHalf, codePage: codePage), codePage: codePage) != upperHalf
        }
        t.expect(notRoundTripping.isEmpty,
                 "TD11: bytes 0x80-0xFF decode and encode back to themselves in all ten code pages",
                 "code pages that do not: \(notRoundTripping)")

        // Guards, which held before the tables and must still hold: ASCII, and ordinary 1251 and
        // 1252 text.
        let ascii: [UInt8] = (0x00...0x7F).map { UInt8($0) }
        let asciiChanged: [UInt32] = measuredUpperHalves.map(\.codePage).filter { codePage in
            scalarValues(TDSEncodings.decode(ascii, codePage: codePage)) != ascii.map { UInt32($0) }
        }
        t.expect(asciiChanged.isEmpty, "TD11 guard: bytes 0x00-0x7F are ASCII in all ten code pages",
                 "code pages that differ: \(asciiChanged)")
        let russian: [UInt8] = [0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2, 0x2C, 0x20, 0xEC, 0xE8, 0xF0]
        let russianText = TDSEncodings.decode(russian, codePage: 1251)
        t.expect(scalarValues(russianText) == scalarValues("Привет, мир"),
                 "TD11 guard: Russian in code page 1251 decodes as before", hexScalars(russianText))
        let german: [UInt8] = [0x4A, 0xFC, 0x72, 0x67, 0x65, 0x6E, 0x20, 0x4D, 0xFC, 0x6C, 0x6C, 0x65, 0x72, 0x2C,
                               0x20, 0x53, 0x74, 0x72, 0x61, 0xDF, 0x65, 0x20, 0x80, 0x35]
        let germanText = TDSEncodings.decode(german, codePage: 1252)
        t.expect(scalarValues(germanText) == scalarValues("J\u{00FC}rgen M\u{00FC}ller, Stra\u{00DF}e \u{20AC}5"),
                 "TD11 guard: German in code page 1252 decodes as before", hexScalars(germanText))
    }
}
