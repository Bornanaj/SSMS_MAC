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
    }
}
