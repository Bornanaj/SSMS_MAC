import Foundation
import TDSKit

public enum SQLAuthenticationType: String, Codable, CaseIterable, Sendable, Identifiable {
    case sqlLogin
    case windows
    case entraIDPassword
    case entraIDAccessToken

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .sqlLogin: return "SQL Server Authentication"
        case .windows: return "Windows Authentication (NTLM)"
        case .entraIDPassword: return "Microsoft Entra ID - Password"
        case .entraIDAccessToken: return "Microsoft Entra ID - Access Token"
        }
    }

    public var needsPassword: Bool {
        switch self {
        case .sqlLogin, .windows, .entraIDPassword: return true
        case .entraIDAccessToken: return false
        }
    }
}

/// A saved connection, equivalent to an entry in SSMS's "Connect to Server" MRU list.
public struct ConnectionProfile: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    /// Raw text as typed: `host`, `host,1433`, `host\SQLEXPRESS`, `tcp:host,1433`.
    public var server: String
    /// `@@SERVERNAME` as the engine reported it on the last successful connection.
    /// Saved connections are listed under this, so an entry typed as an address still
    /// shows up by the name the server calls itself.
    public var discoveredServerName: String?
    public var authentication: SQLAuthenticationType
    public var username: String
    public var domain: String
    public var database: String
    public var savePassword: Bool
    public var encryption: TDSEncryptionMode
    public var trustServerCertificate: Bool
    public var connectTimeoutSeconds: Int
    public var executionTimeoutSeconds: Int
    public var applicationName: String
    public var applicationIntentReadOnly: Bool
    public var multiSubnetFailover: Bool
    public var packetSize: Int
    /// Tints the status bar and tab, like SSMS's "Use custom color".
    public var colorHex: String?
    public var group: String?
    public var createdAt: Date
    public var lastUsed: Date?

    public init(id: UUID = UUID(),
                name: String = "",
                server: String = "",
                discoveredServerName: String? = nil,
                authentication: SQLAuthenticationType = .sqlLogin,
                username: String = "",
                domain: String = "",
                database: String = "",
                savePassword: Bool = true,
                encryption: TDSEncryptionMode = .required,
                trustServerCertificate: Bool = true,
                connectTimeoutSeconds: Int = 15,
                executionTimeoutSeconds: Int = 0,
                applicationName: String = "SSMS for Mac",
                applicationIntentReadOnly: Bool = false,
                multiSubnetFailover: Bool = false,
                packetSize: Int = 4096,
                colorHex: String? = nil,
                group: String? = nil,
                createdAt: Date = Date(),
                lastUsed: Date? = nil) {
        self.id = id
        self.name = name
        self.server = server
        self.discoveredServerName = discoveredServerName
        self.authentication = authentication
        self.username = username
        self.domain = domain
        self.database = database
        self.savePassword = savePassword
        self.encryption = encryption
        self.trustServerCertificate = trustServerCertificate
        self.connectTimeoutSeconds = connectTimeoutSeconds
        self.executionTimeoutSeconds = executionTimeoutSeconds
        self.applicationName = applicationName
        self.applicationIntentReadOnly = applicationIntentReadOnly
        self.multiSubnetFailover = multiSubnetFailover
        self.packetSize = packetSize
        self.colorHex = colorHex
        self.group = group
        self.createdAt = createdAt
        self.lastUsed = lastUsed
    }

    public var displayName: String {
        if !name.isEmpty { return name }
        if let discovered = discoveredServerName, !discovered.isEmpty { return discovered }
        let parsed = TDSConfiguration.parseServerName(server)
        var text = parsed.instance.map { "\(parsed.host)\\\($0)" } ?? parsed.host
        if !username.isEmpty { text += " (\(username))" }
        return text
    }

    /// "host\\instance,port · login" — the second line of the saved connection list,
    /// so the address stays visible once the entry is titled with the server name.
    public var addressDescription: String {
        let parsed = TDSConfiguration.parseServerName(server)
        var text = parsed.instance.map { "\(parsed.host)\\\($0)" } ?? parsed.host
        if let port = parsed.port, port != 1433 { text += ",\(port)" }
        if text.isEmpty { text = server }
        switch authentication {
        case .sqlLogin, .entraIDPassword:
            if !username.isEmpty { text += " · \(username)" }
        case .windows:
            let account = domain.isEmpty ? username : "\(domain)\\\(username)"
            if !account.isEmpty { text += " · \(account)" }
        case .entraIDAccessToken:
            text += " · access token"
        }
        return text
    }

    /// What the engine calls itself, when that is not what this entry is titled. A name
    /// typed by hand wins the title — it was typed on purpose — but the list says which
    /// server actually answered, so two entries can never quietly disagree.
    public var reportedNameNote: String? {
        guard let discovered = discoveredServerName, !discovered.isEmpty,
              displayName.caseInsensitiveCompare(discovered) != .orderedSame else { return nil }
        return discovered
    }

    /// "OMS-01 · 172.31.112.70 · sa" — what a menu row needs to tell two entries that
    /// share a name apart.
    public var pickerLabel: String {
        let address = addressDescription
        return displayName.caseInsensitiveCompare(address) == .orderedSame
            ? address
            : "\(displayName) · \(address)"
    }

    /// Keychain account key for this profile's password.
    public var credentialKey: String {
        let parsed = TDSConfiguration.parseServerName(server)
        let instance = parsed.instance.map { "\\\($0)" } ?? ""
        return "\(parsed.host)\(instance):\(parsed.port ?? 1433):\(authentication.rawValue):\(username)"
    }

    public func makeConfiguration(password: String?,
                                  accessToken: String?,
                                  database overrideDatabase: String? = nil) throws -> TDSConfiguration {
        let parsed = TDSConfiguration.parseServerName(server)
        guard !parsed.host.isEmpty else {
            throw SQLServerError.invalidProfile("Server name is required.")
        }

        let auth: TDSAuthentication
        switch authentication {
        case .sqlLogin, .entraIDPassword:
            auth = .sqlLogin(username: username, password: password ?? "")
        case .windows:
            auth = .ntlm(username: username, password: password ?? "", domain: domain)
        case .entraIDAccessToken:
            guard let accessToken, !accessToken.isEmpty else {
                throw SQLServerError.invalidProfile("An access token is required for this authentication type.")
            }
            auth = .accessToken(accessToken)
        }

        return TDSConfiguration(
            host: parsed.host,
            port: parsed.port ?? 1433,
            // A port typed after the instance (`host\INST,1433`) is where it listens, so the
            // SQL Browser is not asked; TDSKit can only tell 1433 from no port at all here.
            instanceName: parsed.port == nil ? parsed.instance : nil,
            database: overrideDatabase ?? database,
            authentication: auth,
            encryption: encryption,
            trustServerCertificate: trustServerCertificate,
            connectTimeout: .seconds(Int64(max(1, connectTimeoutSeconds))),
            requestTimeout: .seconds(Int64(max(0, executionTimeoutSeconds))),
            applicationName: applicationName,
            packetSize: packetSize,
            readOnlyIntent: applicationIntentReadOnly,
            multiSubnetFailover: multiSubnetFailover
        )
    }
}

extension ConnectionProfile {
    /// Collapses entries that point at the same host, port, authentication and login.
    ///
    /// Two of them are the same connection, and keeping both is how a list ends up
    /// showing one server under two names — one typed by hand long ago, one reported by
    /// the engine. The first entry of each pair wins (callers pass them newest first)
    /// and anything the loser carried that the winner lacks is kept.
    public static func mergedByCredential(_ profiles: [ConnectionProfile]) -> [ConnectionProfile] {
        var result: [ConnectionProfile] = []
        var indexByKey: [String: Int] = [:]
        for profile in profiles {
            let key = profile.credentialKey.lowercased()
            guard let index = indexByKey[key] else {
                indexByKey[key] = result.count
                result.append(profile)
                continue
            }
            if result[index].name.isEmpty { result[index].name = profile.name }
            if (result[index].discoveredServerName ?? "").isEmpty {
                result[index].discoveredServerName = profile.discoveredServerName
            }
            if result[index].database.isEmpty { result[index].database = profile.database }
            if result[index].colorHex == nil { result[index].colorHex = profile.colorHex }
            if result[index].lastUsed == nil { result[index].lastUsed = profile.lastUsed }
        }
        return result
    }
}

public enum SQLServerError: Error, CustomStringConvertible {
    case invalidProfile(String)
    case notConnected
    case objectNotFound(String)
    case unsupportedOperation(String)
    case cancelled

    public var description: String {
        switch self {
        case .invalidProfile(let message): return message
        case .notConnected: return "Not connected to a server."
        case .objectNotFound(let name): return "Object not found: \(name)"
        case .unsupportedOperation(let message): return message
        case .cancelled: return "Operation cancelled."
        }
    }
}
