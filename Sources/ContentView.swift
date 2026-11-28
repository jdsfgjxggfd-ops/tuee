// ============================================================================
// TUEEHUB IPA STUDIO v7.1 — PHẦN 1/5 (XÓA CODE CŨ, DÁN TỪ ĐÂY)
// Ghép lần lượt Phần 1 -> 2 -> 3 -> 4 -> 5 vào cùng 1 file ContentView.swift
// ============================================================================

import Foundation
import SwiftUI
import UIKit
import Security
import UniformTypeIdentifiers
import PDFKit
import QuickLook
import Compression
import CryptoKit
import Observation
import CoreTransferable
import PhotosUI
import Network
#if canImport(ZsignSwift)
import ZsignSwift
#elseif canImport(Zsign)
import Zsign
#endif

// MARK: - Keychain Secure Storage (API Keys & Certificate Passwords — No Plain-Text)
enum KeychainStore: Sendable {
    private static var service: String {
        Bundle.main.bundleIdentifier ?? "com.tueehub.ipastudio.keychain"
    }

    @discardableResult
    static func save(_ value: String, account: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            delete(account: account)
            return true
        }
        guard let data = trimmed.data(using: .utf8) else { return false }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updateAttrs as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    static func read(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let str = String(data: data, encoding: .utf8),
              !str.isEmpty else {
            return nil
        }
        return str
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    static func migrateLegacyUserDefaultsIfNeeded(providerRawValues: [String]) {
        let legacyKeys = [
            "IPAStudio_v55_APIKeys",
            "IPAStudio_v5_APIKeys",
            "IPAStudio_v45_APIKeys"
        ]
        let defaults = UserDefaults.standard
        for storageKey in legacyKeys {
            guard let dict = defaults.dictionary(forKey: storageKey) as? [String: String] else { continue }
            for (rawProvider, secret) in dict {
                let cleanSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanSecret.isEmpty else { continue }

                let targetAccount: String
                if providerRawValues.contains(rawProvider) {
                    targetAccount = rawProvider
                } else if rawProvider.localizedCaseInsensitiveContains("Gemini") {
                    targetAccount = "Google Gemini"
                } else if rawProvider.localizedCaseInsensitiveContains("OpenRouter") {
                    targetAccount = "OpenRouter (Free / All)"
                } else if rawProvider.localizedCaseInsensitiveContains("Groq") {
                    targetAccount = "Groq (Siêu nhanh)"
                } else {
                    targetAccount = rawProvider
                }

                if read(account: targetAccount) == nil {
                    _ = save(cleanSecret, account: targetAccount)
                }
            }
            defaults.removeObject(forKey: storageKey)
        }
    }
}

// MARK: - Lightweight Haptics Helper
@MainActor
enum Haptics {
    static func light() {
        let gen = UIImpactFeedbackGenerator(style: .light)
        gen.prepare()
        gen.impactOccurred()
    }

    static func medium() {
        let gen = UIImpactFeedbackGenerator(style: .medium)
        gen.prepare()
        gen.impactOccurred()
    }

    static func selection() {
        let gen = UISelectionFeedbackGenerator()
        gen.prepare()
        gen.selectionChanged()
    }

    static func success() {
        let gen = UINotificationFeedbackGenerator()
        gen.prepare()
        gen.notificationOccurred(.success)
    }

    static func error() {
        let gen = UINotificationFeedbackGenerator()
        gen.prepare()
        gen.notificationOccurred(.error)
    }
}

// MARK: - Direct App Install Engine v7.1 (Cài thẳng về máy qua OTA itms-services / Local Server)
enum DirectInstallMethod: String, CaseIterable, Identifiable, Codable, Sendable {
    case directInstall = "Cài thẳng về máy (Tự động)"
    case otaSigningServer = "Cài thẳng qua Server ký HTTPS"
    case trollStoreLocal = "Cài thẳng cục bộ (TrollStore)"
    case shareIPA = "Xuất file .IPA (Chia sẻ)"

    var id: String { rawValue }
}

final class LocalIPAServer: @unchecked Sendable {
    static let shared = LocalIPAServer()

    private let queue = DispatchQueue(label: "com.tueehub.localipaserver.v71")
    private var listener: NWListener?
    private var servedFileURL: URL?
    private var servedManifestData: Data = Data()

    func stop() {
        queue.async { [weak self] in
            self?.listener?.cancel()
            self?.listener = nil
        }
    }

    func startServing(
        ipaURL: URL,
        bundleID: String,
        version: String,
        displayName: String
    ) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: ZIPArchiveError.ioFailed("Server nội bộ không khả dụng"))
                    return
                }
                self.listener?.cancel()
                self.servedFileURL = ipaURL

                do {
                    let params = NWParameters.tcp
                    let newListener = try NWListener(using: params, on: .any)
                    var resumed = false

                    newListener.stateUpdateHandler = { [weak self] state in
                        switch state {
                        case .ready:
                            if !resumed, let port = newListener.port?.rawValue {
                                resumed = true
                                let ipaLocalURL = "http://127.0.0.1:\(port)/app.ipa"
                                let plistXML = DirectAppInstaller.buildManifestPlist(
                                    ipaURLString: ipaLocalURL,
                                    bundleID: bundleID,
                                    version: version,
                                    displayName: displayName
                                )
                                self?.servedManifestData = Data(plistXML.utf8)
                                continuation.resume(returning: port)
                            }
                        case .failed(let err):
                            if !resumed {
                                resumed = true
                                continuation.resume(throwing: err)
                            }
                        default:
                            break
                        }
                    }

                    newListener.newConnectionHandler = { [weak self] conn in
                        self?.handleConnection(conn)
                    }

                    self.listener = newListener
                    newListener.start(queue: self.queue)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self,
                  let reqData = data,
                  let reqText = String(data: reqData, encoding: .utf8),
                  let firstLine = reqText.components(separatedBy: "\r\n").first else {
                connection.cancel()
                return
            }

            let parts = firstLine.split(separator: " ")
            let method = parts.first.map(String.init) ?? "GET"
            let path = parts.count > 1 ? String(parts[1]) : "/"
            let isHead = method == "HEAD"

            if path.contains("manifest.plist") {
                let body = self.servedManifestData
                let header = """
                HTTP/1.1 200 OK\r
                Content-Type: text/xml; charset=utf-8\r
                Content-Length: \(body.count)\r
                Connection: close\r
                \r\n
                """
                var payload = Data(header.utf8)
                if !isHead { payload.append(body) }
                connection.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }

            guard let fileURL = self.servedFileURL else {
                let notFound = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(notFound.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }

            let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int64) ?? 0
            let header = """
            HTTP/1.1 200 OK\r
            Content-Type: application/octet-stream\r
            Content-Disposition: attachment; filename="app.ipa"\r
            Content-Length: \(size)\r
            Connection: close\r
            \r\n
            """

            connection.send(content: Data(header.utf8), completion: .contentProcessed { err in
                guard err == nil, !isHead, let handle = try? FileHandle(forReadingFrom: fileURL) else {
                    connection.cancel()
                    return
                }
                self.streamFile(handle: handle, to: connection)
            })
        }
    }

    private func streamFile(handle: FileHandle, to connection: NWConnection) {
        let chunk = (try? handle.read(upToCount: 262_144)) ?? Data()
        if chunk.isEmpty {
            try? handle.close()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        connection.send(content: chunk, completion: .contentProcessed { [weak self] err in
            if err != nil {
                try? handle.close()
                connection.cancel()
                return
            }
            self?.streamFile(handle: handle, to: connection)
        })
    }
}

enum DirectAppInstaller {
    private static let uploadSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 90
        cfg.timeoutIntervalForResource = 300
        return URLSession(configuration: cfg)
    }()

    static func escapeXML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    static func buildManifestPlist(
        ipaURLString: String,
        bundleID: String,
        version: String,
        displayName: String
    ) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>items</key>
            <array>
                <dict>
                    <key>assets</key>
                    <array>
                        <dict>
                            <key>kind</key>
                            <string>software-package</string>
                            <key>url</key>
                            <string>\(escapeXML(ipaURLString))</string>
                        </dict>
                    </array>
                    <key>metadata</key>
                    <dict>
                        <key>bundle-identifier</key>
                        <string>\(escapeXML(bundleID))</string>
                        <key>bundle-version</key>
                        <string>\(escapeXML(version))</string>
                        <key>kind</key>
                        <string>software</string>
                        <key>title</key>
                        <string>\(escapeXML(displayName))</string>
                    </dict>
                </dict>
            </array>
        </dict>
        </plist>
        """
    }

    static let manifestWorkerBaseURL = "https://hidden-band-6e0a.tuan20116377.workers.dev"

    static func wrapITMSManifestURL(_ manifestURLString: String) -> URL? {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#")
        let encoded = manifestURLString.addingPercentEncoding(withAllowedCharacters: allowed) ?? manifestURLString
        return URL(string: "itms-services://?action=download-manifest&url=\(encoded)")
    }

    /// Tạo link itms-services:// qua Cloudflare Worker trỏ về LocalIPAServer (127.0.0.1) trên iPhone
    static func buildSemiLocalITMSURL(
        localIPAURL: String,
        bundleID: String,
        version: String,
        displayName: String
    ) -> URL? {
        guard var comps = URLComponents(string: manifestWorkerBaseURL) else { return nil }
        comps.queryItems = [
            URLQueryItem(name: "ipa", value: localIPAURL),
            URLQueryItem(name: "bid", value: bundleID),
            URLQueryItem(name: "ver", value: version),
            URLQueryItem(name: "name", value: displayName)
        ]
        guard let manifestURL = comps.url?.absoluteString else { return nil }
        return wrapITMSManifestURL(manifestURL)
    }

    /// Ký trực tiếp thư mục .app ngay trên iPhone bằng ZsignSwift (không gửi .p12 lên server)
    static func signOnDevice(
        appBundleURL: URL,
        p12URL: URL,
        provisionURL: URL,
        password: String,
        embedProvision: Bool
    ) async throws {
        #if canImport(ZsignSwift) || canImport(Zsign)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let _ = Zsign.sign(
                appPath: appBundleURL.path,
                provisionPath: provisionURL.path,
                p12Path: p12URL.path,
                p12Password: password,
                entitlementsPath: "",
                removeProvision: !embedProvision,
                completion: { success in
                    if success {
                        continuation.resume(returning: ())
                    } else {
                        continuation.resume(throwing: NSError(
                            domain: "DirectAppInstaller",
                            code: 500,
                            userInfo: [NSLocalizedDescriptionKey: "Ký ứng dụng bằng Zsign thất bại. Kiểm tra lại tệp .p12, mật khẩu hoặc .mobileprovision."]
                        ))
                    }
                }
            )
        }
        #else
        throw NSError(
            domain: "DirectAppInstaller",
            code: 501,
            userInfo: [NSLocalizedDescriptionKey: "Bản build này chưa gắn gói Zsign (khcrysalis/Zsign-Package, nhánh package) trong project.yml. Hãy thêm gói vào project.yml rồi build lại."]
        )
        #endif
    }

    /// Gửi .ipa + .p12 + .mobileprovision + mật khẩu lên Server ký HTTPS (zsign) và nhận link itms-services://
    static func signAndGetInstallURL(
        ipaURL: URL,
        p12URL: URL,
        provisionURL: URL,
        password: String,
        bundleID: String,
        version: String,
        displayName: String,
        serverURLString: String
    ) async throws -> URL {
        let cleanEndpoint = serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let endpointURL = URL(string: cleanEndpoint),
              let scheme = endpointURL.scheme?.lowercased(),
              scheme == "https",
              endpointURL.host != nil else {
            throw NSError(
                domain: "DirectAppInstaller",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "URL Server ký bắt buộc phải dùng chuẩn https:// hợp lệ."]
            )
        }

        let boundary = "TueeHubBoundary-\(UUID().uuidString)"
        let tempMultipartURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload_\(UUID().uuidString).multipart")

        try buildMultipartBodyFile(
            to: tempMultipartURL,
            boundary: boundary,
            fields: [
                ("password", password),
                ("p12_password", password),
                ("bundle_id", bundleID),
                ("bundle_version", version),
                ("bundle_name", displayName)
            ],
            files: [
                ("ipa", ipaURL.lastPathComponent, "application/octet-stream", ipaURL),
                ("p12", p12URL.lastPathComponent, "application/x-pkcs12", p12URL),
                ("mobileprovision", provisionURL.lastPathComponent, "application/octet-stream", provisionURL)
            ]
        )
        defer { try? FileManager.default.removeItem(at: tempMultipartURL) }

        var req = URLRequest(url: endpointURL)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await uploadSession.upload(for: req, fromFile: tempMultipartURL)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw NSError(
                domain: "DirectAppInstaller",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Server ký báo lỗi (\(http.statusCode)): \(String(body.prefix(240)))"]
            )
        }

        if let itms = extractInstallURL(from: data) {
            return itms
        }
        throw NSError(
            domain: "DirectAppInstaller",
            code: 500,
            userInfo: [NSLocalizedDescriptionKey: "Server ký không trả về đường dẫn itms-services:// hoặc manifest_url (.plist) hợp lệ."]
        )
    }

    private static func extractInstallURL(from data: Data) -> URL? {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["install_url", "itms_url", "ota_url", "url"] {
                if let raw = json[key] as? String {
                    if raw.hasPrefix("itms-services://"), let u = URL(string: raw) { return u }
                    if raw.hasPrefix("https://"), raw.lowercased().contains(".plist") {
                        return wrapITMSManifestURL(raw)
                    }
                }
            }
            for key in ["manifest_url", "plist_url", "plist"] {
                if let raw = json[key] as? String, raw.hasPrefix("https://") {
                    return wrapITMSManifestURL(raw)
                }
            }
        }
        if let rawText = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if rawText.hasPrefix("itms-services://"), let u = URL(string: rawText) { return u }
            if rawText.hasPrefix("https://"), rawText.lowercased().contains(".plist") {
                return wrapITMSManifestURL(rawText)
            }
        }
        return nil
    }

    private static func buildMultipartBodyFile(
        to destURL: URL,
        boundary: String,
        fields: [(name: String, value: String)],
        files: [(name: String, fileName: String, mime: String, url: URL)]
    ) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destURL.path) { try? fm.removeItem(at: destURL) }
        fm.createFile(atPath: destURL.path, contents: nil)

        let out = try FileHandle(forWritingTo: destURL)
        defer { try? out.close() }

        for field in fields {
            let block = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field.name)\"\r\n\r\n\(field.value)\r\n"
            try out.write(contentsOf: Data(block.utf8))
        }

        for file in files {
            let header = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(file.name)\"; filename=\"\(file.fileName)\"\r\nContent-Type: \(file.mime)\r\n\r\n"
            try out.write(contentsOf: Data(header.utf8))
            let input = try FileHandle(forReadingFrom: file.url)
            defer { try? input.close() }
            while true {
                let chunk = (try? input.read(upToCount: 1_048_576)) ?? Data()
                if chunk.isEmpty { break }
                try out.write(contentsOf: chunk)
            }
            try out.write(contentsOf: Data("\r\n".utf8))
        }

        try out.write(contentsOf: Data("--\(boundary)--\r\n".utf8))
    }
}

// MARK: - Certificate Vault Models & Real PKCS#12 / MobileProvision Validator
enum ProvisionProfileType: String, Codable, Sendable {
    case development = "Development"
    case adHoc = "Ad-Hoc"
    case enterprise = "Enterprise"
    case appStore = "Distribution"
}

struct ParsedMobileProvision: Codable, Hashable, Sendable {
    let profileName: String
    let teamName: String
    let teamIdentifier: String
    let appIDName: String
    let applicationIdentifier: String
    let uuid: String
    let creationDate: Date?
    let expirationDate: Date?
    let provisionedDeviceCount: Int
    let provisionsAllDevices: Bool
    let profileType: ProvisionProfileType

    var isExpired: Bool {
        guard let exp = expirationDate else { return false }
        return exp < Date()
    }

    var daysRemaining: Int? {
        guard let exp = expirationDate else { return nil }
        return Calendar.current.dateComponents([.day], from: Date(), to: exp).day
    }

    var fixedBundleID: String? {
        guard !applicationIdentifier.isEmpty else { return nil }
        let parts = applicationIdentifier.split(separator: ".", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        let suffix = String(parts[1])
        return suffix.contains("*") ? nil : suffix
    }
}

struct CertificateProfile: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let displayName: String
    let p12FileName: String
    let provisionFileName: String
    let p12StoredFileName: String
    let provisionStoredFileName: String
    let commonName: String
    let provision: ParsedMobileProvision
    let importedAt: Date

    var isExpired: Bool { provision.isExpired }

    var statusLabel: String {
        if isExpired { return "Đã hết hạn" }
        if let days = provision.daysRemaining {
            if days <= 14 { return "Sắp hết hạn (\(max(days, 0)) ngày)" }
            return "Hợp lệ • Còn \(days) ngày"
        }
        return "Hợp lệ"
    }

    var keychainPasswordAccount: String {
        "TueeHub_CertPwd_\(id.uuidString)"
    }
}

enum CertificateError: LocalizedError, Sendable {
    case missingP12
    case missingProvision
    case emptyPassword
    case invalidP12Password
    case corruptedP12(status: OSStatus)
    case missingIdentityInP12
    case invalidProvision(String)
    case storageFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingP12:
            return "Vui lòng chọn tệp chứng chỉ đuôi .p12."
        case .missingProvision:
            return "Vui lòng chọn tệp cấu hình đuôi .mobileprovision."
        case .emptyPassword:
            return "Vui lòng nhập mật khẩu của tệp .p12."
        case .invalidP12Password:
            return "Mật khẩu .p12 không đúng. Vui lòng kiểm tra lại."
        case .corruptedP12(let status):
            return "Tệp .p12 không hợp lệ hoặc bị hỏng (Mã lỗi Security: \(status))."
        case .missingIdentityInP12:
            return "Không tìm thấy danh tính ký (Identity / Private Key) bên trong tệp .p12."
        case .invalidProvision(let detail):
            return "Tệp .mobileprovision không hợp lệ: \(detail)"
        case .storageFailed(let detail):
            return "Không thể lưu chứng chỉ: \(detail)"
        }
    }
}

enum CertificateValidator {
    static var certificatesDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Certificates_v7", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var metadataURL: URL {
        certificatesDirectory.appendingPathComponent("certificates_index.json")
    }

    static func storedP12URL(for cert: CertificateProfile) -> URL {
        certificatesDirectory.appendingPathComponent(cert.p12StoredFileName)
    }

    static func storedProvisionURL(for cert: CertificateProfile) -> URL {
        certificatesDirectory.appendingPathComponent(cert.provisionStoredFileName)
    }

    static func filesExist(for cert: CertificateProfile) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: storedP12URL(for: cert).path)
            && fm.fileExists(atPath: storedProvisionURL(for: cert).path)
    }

    static func verifyP12(data: Data, password: String) throws -> String {
        let cleanPwd = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPwd.isEmpty else { throw CertificateError.emptyPassword }

        let options: [String: Any] = [kSecImportExportPassphrase as String: cleanPwd]
        var rawItems: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &rawItems)

        if status == errSecAuthFailed {
            throw CertificateError.invalidP12Password
        }
        guard status == errSecSuccess else {
            throw CertificateError.corruptedP12(status: status)
        }
        guard let items = rawItems as? [[String: Any]], !items.isEmpty else {
            throw CertificateError.missingIdentityInP12
        }

        for item in items {
            if let rawIdentity = item[kSecImportItemIdentity as String],
               CFGetTypeID(rawIdentity as CFTypeRef) == SecIdentityGetTypeID() {
                let identity = rawIdentity as! SecIdentity
                var certRef: SecCertificate?
                if SecIdentityCopyCertificate(identity, &certRef) == errSecSuccess,
                   let cert = certRef {
                    let summary = (SecCertificateCopySubjectSummary(cert) as String?)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    return (summary?.isEmpty == false) ? summary! : "iOS Signing Certificate"
                }
                return "iOS Signing Certificate"
            }
        }
        throw CertificateError.missingIdentityInP12
    }

    static func parseMobileProvision(data: Data) throws -> ParsedMobileProvision {
        guard let start = data.range(of: Data("<plist".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex) else {
            throw CertificateError.invalidProvision("Không tìm thấy dữ liệu Plist bên trong tệp.")
        }

        let xmlData = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: xmlData, options: [], format: nil) as? [String: Any] else {
            throw CertificateError.invalidProvision("Không giải mã được cấu trúc XML Plist.")
        }

        let name = (plist["Name"] as? String) ?? "MobileProvision"
        let teamName = (plist["TeamName"] as? String) ?? "Unknown Team"
        let teamID = ((plist["TeamIdentifier"] as? [String])?.first) ?? "N/A"
        let appIDName = (plist["AppIDName"] as? String) ?? name
        let uuid = (plist["UUID"] as? String) ?? UUID().uuidString
        let creationDate = plist["CreationDate"] as? Date
        let expirationDate = plist["ExpirationDate"] as? Date
        let devices = (plist["ProvisionedDevices"] as? [String]) ?? []
        let allDevices = (plist["ProvisionsAllDevices"] as? Bool) ?? false

        let entitlements = (plist["Entitlements"] as? [String: Any]) ?? [:]
        let appIdentifier = (entitlements["application-identifier"] as? String) ?? ""
        let getTaskAllow = (entitlements["get-task-allow"] as? Bool) ?? false

        let profileType: ProvisionProfileType
        if allDevices {
            profileType = .enterprise
        } else if getTaskAllow {
            profileType = .development
        } else if !devices.isEmpty {
            profileType = .adHoc
        } else {
            profileType = .appStore
        }

        return ParsedMobileProvision(
            profileName: name,
            teamName: teamName,
            teamIdentifier: teamID,
            appIDName: appIDName,
            applicationIdentifier: appIdentifier,
            uuid: uuid,
            creationDate: creationDate,
            expirationDate: expirationDate,
            provisionedDeviceCount: devices.count,
            provisionsAllDevices: allDevices,
            profileType: profileType
        )
    }

    static func importAndValidate(
        p12URL: URL,
        provisionURL: URL,
        password: String,
        customDisplayName: String? = nil
    ) throws -> CertificateProfile {
        let p12Scope = p12URL.startAccessingSecurityScopedResource()
        defer { if p12Scope { p12URL.stopAccessingSecurityScopedResource() } }

        let provScope = provisionURL.startAccessingSecurityScopedResource()
        defer { if provScope { provisionURL.stopAccessingSecurityScopedResource() } }

        guard let p12Data = try? Data(contentsOf: p12URL), !p12Data.isEmpty else {
            throw CertificateError.storageFailed("Không đọc được dữ liệu từ tệp .p12.")
        }
        guard let provData = try? Data(contentsOf: provisionURL), !provData.isEmpty else {
            throw CertificateError.storageFailed("Không đọc được dữ liệu từ tệp .mobileprovision.")
        }

        let commonName = try verifyP12(data: p12Data, password: password)
        let parsedProv = try parseMobileProvision(data: provData)

        let id = UUID()
        let p12Stored = "\(id.uuidString).p12"
        let provStored = "\(id.uuidString).mobileprovision"
        let p12Dest = certificatesDirectory.appendingPathComponent(p12Stored)
        let provDest = certificatesDirectory.appendingPathComponent(provStored)

        do {
            try p12Data.write(to: p12Dest, options: .atomic)
            try provData.write(to: provDest, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: p12Dest)
            try? FileManager.default.removeItem(at: provDest)
            throw CertificateError.storageFailed(error.localizedDescription)
        }

        let cleanCustom = customDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = !cleanCustom.isEmpty ? cleanCustom : parsedProv.teamName

        let profile = CertificateProfile(
            id: id,
            displayName: title,
            p12FileName: p12URL.lastPathComponent,
            provisionFileName: provisionURL.lastPathComponent,
            p12StoredFileName: p12Stored,
            provisionStoredFileName: provStored,
            commonName: commonName,
            provision: parsedProv,
            importedAt: Date()
        )

        guard KeychainStore.save(password, account: profile.keychainPasswordAccount) else {
            try? FileManager.default.removeItem(at: p12Dest)
            try? FileManager.default.removeItem(at: provDest)
            throw CertificateError.storageFailed("Không lưu được mật khẩu vào Keychain.")
        }

        return profile
    }

    static func loadAllProfiles() -> [CertificateProfile] {
        guard let data = try? Data(contentsOf: metadataURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let list = (try? decoder.decode([CertificateProfile].self, from: data)) ?? []
        return list.filter { filesExist(for: $0) }
    }

    static func saveAllProfiles(_ list: [CertificateProfile]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(list) {
            try? data.write(to: metadataURL, options: .atomic)
        }
    }

    static func removeStoredFiles(for cert: CertificateProfile) {
        let fm = FileManager.default
        try? fm.removeItem(at: storedP12URL(for: cert))
        try? fm.removeItem(at: storedProvisionURL(for: cert))
        KeychainStore.delete(account: cert.keychainPasswordAccount)
    }
}

// MARK: - Attachment Models
enum AttachmentKind: String, Codable, Sendable {
    case image
    case pdf
    case text
    case office
    case archive
    case unsupported
}

struct ChatAttachment: Identifiable, Hashable, Sendable {
    let id: UUID
    let fileName: String
    let fileExtension: String
    let localURL: URL
    let fileSizeBytes: Int64
    let kind: AttachmentKind
    let extractedText: String?
    let imageJPEGData: Data?
    let imageThumbnailData: Data?
    let summaryNote: String

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
    }

    var estimatedTokens: Int {
        if kind == .image { return 260 }
        guard let text = extractedText, !text.isEmpty else { return 20 }
        return max(1, text.count / 4)
    }

    var systemImage: String {
        switch kind {
        case .image: return "photo.fill"
        case .pdf: return "doc.richtext.fill"
        case .text: return "doc.text.fill"
        case .office: return "doc.badge.gearshape.fill"
        case .archive: return "doc.zipper"
        case .unsupported: return "exclamationmark.triangle.fill"
        }
    }

    var tintColor: Color {
        switch kind {
        case .image: return Color.orange
        case .pdf: return Color.red
        case .text: return Color.blue
        case .office: return Color.green
        case .archive: return Color.purple
        case .unsupported: return Color.secondary
        }
    }

    var badgeText: String {
        let ext = fileExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        if ext.isEmpty { return "FILE" }
        return String(ext.uppercased().prefix(5))
    }

    var shortNote: String {
        let head = summaryNote.components(separatedBy: " (").first ?? summaryNote
        return head.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func == (lhs: ChatAttachment, rhs: ChatAttachment) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

enum AttachmentError: LocalizedError, Sendable {
    case fileTooLarge(name: String, limitMB: Int)
    case unreadable(name: String, reason: String)
    case unsupportedFormat(name: String, detail: String)

    var errorDescription: String? {
        switch self {
        case .fileTooLarge(let name, let limitMB):
            return "Tệp \"\(name)\" vượt quá giới hạn \(limitMB) MB."
        case .unreadable(let name, let reason):
            return "Không đọc được \"\(name)\": \(reason)"
        case .unsupportedFormat(let name, let detail):
            return "Chưa hỗ trợ trích xuất \"\(name)\": \(detail)"
        }
    }
}

// MARK: - Async Multi-Format File Processor
enum AttachmentProcessor {
    static let maxFileSizeBytes: Int64 = 25 * 1024 * 1024
    static let maxExtractedChars: Int = 48_000
    static let maxZIPUnpackedBytes: Int = 12 * 1024 * 1024

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "heic", "heif", "gif", "bmp", "tiff"
    ]

    private static let textExtensions: Set<String> = [
        "txt", "md", "markdown", "json", "csv", "tsv", "xml", "plist", "strings",
        "entitlements", "yaml", "yml", "toml", "ini", "cfg", "conf", "log",
        "swift", "m", "mm", "h", "hpp", "c", "cpp", "cs", "java", "kt", "kts",
        "py", "js", "jsx", "ts", "tsx", "html", "htm", "css", "scss", "sql",
        "sh", "zsh", "bash", "lua", "luau", "rb", "go", "rs", "php", "dart", "gradle"
    ]

    private static let officeZipExtensions: Set<String> = ["docx", "xlsx", "pptx"]
    private static let legacyOfficeExtensions: Set<String> = ["doc", "xls", "ppt"]

    static var cacheDirectory: URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TueeHubChatAttachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func cleanupOldCache(olderThanHours: Double = 48) {
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            let dir = cacheDirectory
            guard let files = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey]
            ) else { return }
            let cutoff = Date().addingTimeInterval(-olderThanHours * 3600)
            for file in files {
                if let modDate = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   modDate < cutoff {
                    try? fm.removeItem(at: file)
                }
            }
        }
    }

    static func cacheSizeBytes() -> Int64 {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        return files.reduce(0) { sum, url in
            sum + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    static func clearAllCache() {
        let fm = FileManager.default
        let dir = cacheDirectory
        if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for f in files { try? fm.removeItem(at: f) }
        }
    }

    static func process(
        sourceURL: URL,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> ChatAttachment {
        try await Task.detached(priority: .userInitiated) {
            let needsSecurityScope = sourceURL.startAccessingSecurityScopedResource()
            defer {
                if needsSecurityScope {
                    sourceURL.stopAccessingSecurityScopedResource()
                }
            }

            let fileName = sourceURL.lastPathComponent
            let ext = sourceURL.pathExtension.lowercased()
            onProgress?(0.08, "Đang kiểm tra \(fileName)...")

            let fm = FileManager.default
            let resourceValues = try? sourceURL.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            if resourceValues?.isDirectory == true {
                throw AttachmentError.unsupportedFormat(
                    name: fileName,
                    detail: "Không hỗ trợ đính kèm trực tiếp thư mục. Hãy nén thành .zip trước."
                )
            }

            let fileSize = Int64(resourceValues?.fileSize ?? 0)
            if fileSize > maxFileSizeBytes {
                throw AttachmentError.fileTooLarge(name: fileName, limitMB: Int(maxFileSizeBytes / (1024 * 1024)))
            }

            let id = UUID()
            let safeDest = cacheDirectory.appendingPathComponent("\(id.uuidString)_\(fileName)")
            if fm.fileExists(atPath: safeDest.path) {
                try? fm.removeItem(at: safeDest)
            }
            try fm.copyItem(at: sourceURL, to: safeDest)

            let verifiedSize = Int64((try? fm.attributesOfItem(atPath: safeDest.path)[.size] as? Int64) ?? fileSize)
            if verifiedSize > maxFileSizeBytes {
                try? fm.removeItem(at: safeDest)
                throw AttachmentError.fileTooLarge(name: fileName, limitMB: Int(maxFileSizeBytes / (1024 * 1024)))
            }

            try Task.checkCancellation()
            onProgress?(0.25, "Đang xử lý \(fileName)...")

            if imageExtensions.contains(ext) {
                let rawData = try Data(contentsOf: safeDest)
                guard let image = UIImage(data: rawData) else {
                    throw AttachmentError.unreadable(name: fileName, reason: "Dữ liệu ảnh bị hỏng.")
                }
                onProgress?(0.65, "Đang tối ưu kích thước ảnh...")
                let resizedJPEG = downscaleToJPEG(image: image, maxSide: 1600, quality: 0.78)
                let thumbJPEG = downscaleToJPEG(image: image, maxSide: 180, quality: 0.75)
                onProgress?(1.0, "Hoàn tất ảnh")
                let pxW = Int(image.size.width * image.scale)
                let pxH = Int(image.size.height * image.scale)
                return ChatAttachment(
                    id: id,
                    fileName: fileName,
                    fileExtension: ext,
                    localURL: safeDest,
                    fileSizeBytes: verifiedSize,
                    kind: .image,
                    extractedText: nil,
                    imageJPEGData: resizedJPEG,
                    imageThumbnailData: thumbJPEG,
                    summaryNote: "Ảnh \(pxW)×\(pxH) px (gửi trực tiếp cho AI)"
                )
            }

            if ext == "pdf" {
                guard let doc = PDFDocument(url: safeDest) else {
                    throw AttachmentError.unreadable(name: fileName, reason: "Không mở được tài liệu PDF.")
                }
                if doc.isLocked {
                    throw AttachmentError.unsupportedFormat(name: fileName, detail: "PDF có mật khẩu bảo vệ.")
                }
                let pageCount = doc.pageCount
                var pagesText: [String] = []
                var currentChars = 0
                var truncated = false

                for idx in 0..<pageCount {
                    try Task.checkCancellation()
                    if idx % 3 == 0 || idx == pageCount - 1 {
                        let p = 0.25 + 0.7 * (Double(idx + 1) / Double(max(pageCount, 1)))
                        onProgress?(p, "Đang trích PDF trang \(idx + 1)/\(pageCount)...")
                    }
                    if let pageStr = doc.page(at: idx)?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !pageStr.isEmpty {
                        let block = "[Trang \(idx + 1)]\n\(pageStr)"
                        if currentChars + block.count > maxExtractedChars {
                            let remain = max(0, maxExtractedChars - currentChars)
                            if remain > 120 {
                                pagesText.append(String(block.prefix(remain)))
                            }
                            truncated = true
                            break
                        }
                        pagesText.append(block)
                        currentChars += block.count
                    }
                }

                let combined = pagesText.joined(separator: "\n\n")
                let note: String
                if combined.isEmpty {
                    note = "PDF \(pageCount) trang (dạng ảnh scan, không có văn bản chọn được)"
                } else if truncated {
                    note = "PDF \(pageCount) trang (đã trích \(maxExtractedChars) ký tự đầu)"
                } else {
                    note = "PDF \(pageCount) trang"
                }

                onProgress?(1.0, "Hoàn tất PDF")
                return ChatAttachment(
                    id: id,
                    fileName: fileName,
                    fileExtension: ext,
                    localURL: safeDest,
                    fileSizeBytes: verifiedSize,
                    kind: .pdf,
                    extractedText: combined.isEmpty ? nil : combined,
                    imageJPEGData: nil,
                    imageThumbnailData: nil,
                    summaryNote: note
                )
            }

            if textExtensions.contains(ext) {
                onProgress?(0.6, "Đang đọc nội dung văn bản...")
                let text: String
                if ext == "plist", let xml = PlistHelper.plistToXMLString(url: safeDest) {
                    text = xml
                } else if let utf8 = try? String(contentsOf: safeDest, encoding: .utf8) {
                    text = utf8
                } else if let latin = try? String(contentsOf: safeDest, encoding: .isoLatin1) {
                    text = latin
                } else {
                    throw AttachmentError.unreadable(name: fileName, reason: "Không giải mã được bảng mã văn bản.")
                }

                let (clipped, wasClipped) = clipText(text, limit: maxExtractedChars)
                onProgress?(1.0, "Hoàn tất")
                return ChatAttachment(
                    id: id,
                    fileName: fileName,
                    fileExtension: ext,
                    localURL: safeDest,
                    fileSizeBytes: verifiedSize,
                    kind: .text,
                    extractedText: clipped,
                    imageJPEGData: nil,
                    imageThumbnailData: nil,
                    summaryNote: wasClipped ? "Văn bản (đã cắt còn \(maxExtractedChars) ký tự)" : "Văn bản (\(text.count) ký tự)"
                )
            }

            if officeZipExtensions.contains(ext) {
                onProgress?(0.45, "Đang giải nén cấu trúc \(ext.uppercased())...")
                let extracted: String
                switch ext {
                case "docx": extracted = try extractDOCX(from: safeDest)
                case "xlsx": extracted = try extractXLSX(from: safeDest)
                case "pptx": extracted = try extractPPTX(from: safeDest)
                default: extracted = ""
                }
                let (clipped, wasClipped) = clipText(extracted, limit: maxExtractedChars)
                onProgress?(1.0, "Hoàn tất \(ext.uppercased())")
                let note: String
                if clipped.isEmpty {
                    note = "\(ext.uppercased()) không có văn bản trích xuất được"
                } else if wasClipped {
                    note = "\(ext.uppercased()) (đã trích \(maxExtractedChars) ký tự đầu)"
                } else {
                    note = "\(ext.uppercased()) (\(clipped.count) ký tự)"
                }
                return ChatAttachment(
                    id: id,
                    fileName: fileName,
                    fileExtension: ext,
                    localURL: safeDest,
                    fileSizeBytes: verifiedSize,
                    kind: .office,
                    extractedText: clipped.isEmpty ? nil : clipped,
                    imageJPEGData: nil,
                    imageThumbnailData: nil,
                    summaryNote: note
                )
            }

            if legacyOfficeExtensions.contains(ext) {
                throw AttachmentError.unsupportedFormat(
                    name: fileName,
                    detail: "Định dạng Office cũ (.\(ext)) chưa hỗ trợ trích text. Hãy lưu sang .\(ext)x hoặc .pdf."
                )
            }

            if ext == "zip" || ext == "ipa" {
                onProgress?(0.5, "Đang liệt kê cấu trúc gói nén...")
                let summary = try extractZIPSummary(from: safeDest)
                let (clipped, _) = clipText(summary, limit: maxExtractedChars)
                onProgress?(1.0, "Hoàn tất gói nén")
                return ChatAttachment(
                    id: id,
                    fileName: fileName,
                    fileExtension: ext,
                    localURL: safeDest,
                    fileSizeBytes: verifiedSize,
                    kind: .archive,
                    extractedText: clipped,
                    imageJPEGData: nil,
                    imageThumbnailData: nil,
                    summaryNote: "Gói nén .\(ext) (đã đọc danh sách tệp & text nhỏ)"
                )
            }

            let sampleHandle = try FileHandle(forReadingFrom: safeDest)
            defer { try? sampleHandle.close() }
            let probe = (try? sampleHandle.read(upToCount: 4096)) ?? Data()
            if !probe.isEmpty, isLikelyUTF8Text(probe),
               let fullText = try? String(contentsOf: safeDest, encoding: .utf8) {
                let (clipped, wasClipped) = clipText(fullText, limit: maxExtractedChars)
                onProgress?(1.0, "Hoàn tất")
                return ChatAttachment(
                    id: id,
                    fileName: fileName,
                    fileExtension: ext,
                    localURL: safeDest,
                    fileSizeBytes: verifiedSize,
                    kind: .text,
                    extractedText: clipped,
                    imageJPEGData: nil,
                    imageThumbnailData: nil,
                    summaryNote: wasClipped ? "Tệp văn bản (đã cắt \(maxExtractedChars) ký tự)" : "Tệp văn bản"
                )
            }

            throw AttachmentError.unsupportedFormat(
                name: fileName,
                detail: "Định dạng nhị phân (.\(ext.isEmpty ? "không rõ" : ext)) chưa hỗ trợ trích xuất văn bản cho AI."
            )
        }.value
    }

    static func processImageData(_ data: Data, suggestedName: String = "Photo.jpg") async throws -> ChatAttachment {
        try await Task.detached(priority: .userInitiated) {
            if Int64(data.count) > maxFileSizeBytes {
                throw AttachmentError.fileTooLarge(name: suggestedName, limitMB: Int(maxFileSizeBytes / (1024 * 1024)))
            }
            try Task.checkCancellation()

            guard let image = UIImage(data: data) else {
                throw AttachmentError.unreadable(name: suggestedName, reason: "Dữ liệu ảnh bị hỏng.")
            }

            let id = UUID()
            let jpeg = downscaleToJPEG(image: image, maxSide: 1600, quality: 0.78)
            let thumb = downscaleToJPEG(image: image, maxSide: 180, quality: 0.75)
            guard !jpeg.isEmpty else {
                throw AttachmentError.unreadable(name: suggestedName, reason: "Không mã hóa được ảnh JPEG.")
            }

            let safeDest = cacheDirectory.appendingPathComponent("\(id.uuidString)_\(suggestedName)")
            try jpeg.write(to: safeDest, options: .atomic)

            let pxW = Int(image.size.width * image.scale)
            let pxH = Int(image.size.height * image.scale)
            return ChatAttachment(
                id: id,
                fileName: suggestedName,
                fileExtension: "jpg",
                localURL: safeDest,
                fileSizeBytes: Int64(jpeg.count),
                kind: .image,
                extractedText: nil,
                imageJPEGData: jpeg,
                imageThumbnailData: thumb,
                summaryNote: "Ảnh \(pxW)×\(pxH) px"
            )
        }.value
    }

    static func processPastedText(_ text: String, suggestedName: String = "Clipboard.txt") async throws -> ChatAttachment {
        try await Task.detached(priority: .userInitiated) {
            let id = UUID()
            let data = Data(text.utf8)
            let safeDest = cacheDirectory.appendingPathComponent("\(id.uuidString)_\(suggestedName)")
            try data.write(to: safeDest, options: .atomic)

            let (clipped, wasClipped) = clipText(text, limit: maxExtractedChars)
            let ext = (suggestedName as NSString).pathExtension.lowercased()
            return ChatAttachment(
                id: id,
                fileName: suggestedName,
                fileExtension: ext.isEmpty ? "txt" : ext,
                localURL: safeDest,
                fileSizeBytes: Int64(data.count),
                kind: .text,
                extractedText: clipped,
                imageJPEGData: nil,
                imageThumbnailData: nil,
                summaryNote: wasClipped ? "Clipboard (đã cắt \(maxExtractedChars) ký tự)" : "Clipboard (\(text.count) ký tự)"
            )
        }.value
    }

    @MainActor
    static func processImage(_ image: UIImage, suggestedName: String = "Image.jpg") async throws -> ChatAttachment {
        guard let data = image.jpegData(compressionQuality: 0.95) ?? image.pngData() else {
            throw AttachmentError.unreadable(name: suggestedName, reason: "Không mã hóa được ảnh.")
        }
        return try await processImageData(data, suggestedName: suggestedName)
    }

    private static func clipText(_ text: String, limit: Int) -> (String, Bool) {
        if text.count <= limit { return (text, false) }
        return (String(text.prefix(limit)) + "\n\n[...Đã cắt bớt do vượt giới hạn ngữ cảnh...]", true)
    }

    private static func isLikelyUTF8Text(_ data: Data) -> Bool {
        if data.contains(0) { return false }
        return String(data: data, encoding: .utf8) != nil
    }

    private static func downscaleToJPEG(image: UIImage, maxSide: CGFloat, quality: CGFloat) -> Data {
        let pixelW = image.size.width * image.scale
        let pixelH = image.size.height * image.scale
        let longest = max(pixelW, pixelH)
        let scaleFactor = longest > maxSide ? (maxSide / longest) : 1.0
        let targetSize = CGSize(
            width: max(1, floor(pixelW * scaleFactor)),
            height: max(1, floor(pixelH * scaleFactor))
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let rendered = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return rendered.jpegData(compressionQuality: quality) ?? Data()
    }

    private static func extractDOCX(from url: URL) throws -> String {
        let entries = try ZIPArchive.readEntriesData(
            zipURL: url,
            matching: { path in
                path == "word/document.xml"
                || (path.hasPrefix("word/header") && path.hasSuffix(".xml"))
                || (path.hasPrefix("word/footer") && path.hasSuffix(".xml"))
            },
            maxTotalBytes: maxZIPUnpackedBytes
        )
        guard let docData = entries["word/document.xml"] else {
            throw AttachmentError.unreadable(name: url.lastPathComponent, reason: "Không tìm thấy word/document.xml bên trong DOCX.")
        }
        return DOCXTextParser().parse(data: docData)
    }

    private static func extractXLSX(from url: URL) throws -> String {
        let entries = try ZIPArchive.readEntriesData(
            zipURL: url,
            matching: { path in
                path == "xl/sharedStrings.xml"
                || (path.hasPrefix("xl/worksheets/sheet") && path.hasSuffix(".xml"))
            },
            maxTotalBytes: maxZIPUnpackedBytes
        )

        let sharedStrings: [String]
        if let ssData = entries["xl/sharedStrings.xml"] {
            sharedStrings = XLSXSharedStringsParser().parse(data: ssData)
        } else {
            sharedStrings = []
        }

        let sheetKeys = entries.keys
            .filter { $0.hasPrefix("xl/worksheets/sheet") && $0.hasSuffix(".xml") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }

        guard !sheetKeys.isEmpty else {
            throw AttachmentError.unreadable(name: url.lastPathComponent, reason: "Không tìm thấy worksheet nào trong XLSX.")
        }

        var output: [String] = []
        for key in sheetKeys {
            guard let data = entries[key] else { continue }
            let sheetName = (key as NSString).lastPathComponent.replacingOccurrences(of: ".xml", with: "")
            let tableText = XLSXSheetParser(sharedStrings: sharedStrings).parse(data: data)
            if !tableText.isEmpty {
                output.append("=== \(sheetName.uppercased()) ===\n\(tableText)")
            }
        }
        return output.joined(separator: "\n\n")
    }

    private static func extractPPTX(from url: URL) throws -> String {
        let entries = try ZIPArchive.readEntriesData(
            zipURL: url,
            matching: { path in
                path.hasPrefix("ppt/slides/slide") && path.hasSuffix(".xml")
            },
            maxTotalBytes: maxZIPUnpackedBytes
        )

        let slideKeys = entries.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        guard !slideKeys.isEmpty else {
            throw AttachmentError.unreadable(name: url.lastPathComponent, reason: "Không tìm thấy slide nào trong PPTX.")
        }

        var output: [String] = []
        for (idx, key) in slideKeys.enumerated() {
            guard let data = entries[key] else { continue }
            let text = PPTXSlideParser().parse(data: data)
            if !text.isEmpty {
                output.append("[Slide \(idx + 1)]\n\(text)")
            }
        }
        return output.joined(separator: "\n\n")
    }

    private static func extractZIPSummary(from url: URL) throws -> String {
        let list = try ZIPArchive.listEntries(zipURL: url, maxEntries: 300)
        var lines: [String] = ["Danh sách tệp trong gói (\(list.count) mục hiển thị):"]
        for item in list.prefix(180) {
            let sizeStr = item.isDirectory
                ? "dir"
                : ByteCountFormatter.string(fromByteCount: Int64(item.uncompressedSize), countStyle: .file)
            lines.append("- \(item.path) (\(sizeStr))")
        }

        let readableExts = textExtensions
        var pickedCount = 0
        let smallTexts = try ZIPArchive.readEntriesData(
            zipURL: url,
            matching: { path in
                guard pickedCount < 5 else { return false }
                let ext = (path as NSString).pathExtension.lowercased()
                guard readableExts.contains(ext) else { return false }
                if let meta = list.first(where: { $0.path == path }), meta.uncompressedSize <= 120_000 {
                    pickedCount += 1
                    return true
                }
                return false
            },
            maxTotalBytes: 600_000
        )

        if !smallTexts.isEmpty {
            lines.append("\n=== NỘI DUNG TỆP VĂN BẢN BÊN TRONG ===")
            for (path, data) in smallTexts.sorted(by: { $0.key < $1.key }) {
                if let str = String(data: data, encoding: .utf8) {
                    lines.append("--- \(path) ---\n\(String(str.prefix(6000)))")
                }
            }
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Local XML Parsers
private final class DOCXTextParser: NSObject, XMLParserDelegate {
    private var result = ""
    private var insideText = false

    func parse(data: Data) -> String {
        result = ""
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = elementName.components(separatedBy: ":").last ?? elementName
        if local == "t" { insideText = true }
        else if local == "tab" { result += "\t" }
        else if local == "br" { result += "\n" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if insideText { result += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.components(separatedBy: ":").last ?? elementName
        if local == "t" { insideText = false }
        else if local == "p", !result.hasSuffix("\n") { result += "\n" }
    }
}

private final class XLSXSharedStringsParser: NSObject, XMLParserDelegate {
    private var strings: [String] = []
    private var currentItem = ""
    private var insideT = false

    func parse(data: Data) -> [String] {
        strings = []
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return strings
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = elementName.components(separatedBy: ":").last ?? elementName
        if local == "si" { currentItem = "" }
        else if local == "t" { insideT = true }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if insideT { currentItem += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.components(separatedBy: ":").last ?? elementName
        if local == "t" { insideT = false }
        else if local == "si" { strings.append(currentItem) }
    }
}

private final class XLSXSheetParser: NSObject, XMLParserDelegate {
    private let sharedStrings: [String]
    private var rows: [String] = []
    private var currentRowCells: [String] = []
    private var currentCellType: String = ""
    private var currentValue: String = ""
    private var captureValue = false

    init(sharedStrings: [String]) { self.sharedStrings = sharedStrings }

    func parse(data: Data) -> String {
        rows = []
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return rows.joined(separator: "\n")
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = elementName.components(separatedBy: ":").last ?? elementName
        if local == "row" { currentRowCells = [] }
        else if local == "c" {
            currentCellType = attributeDict["t"] ?? ""
            currentValue = ""
        } else if local == "v" || local == "t" { captureValue = true }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if captureValue { currentValue += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.components(separatedBy: ":").last ?? elementName
        if local == "v" || local == "t" { captureValue = false }
        else if local == "c" {
            let trimmed = currentValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if currentCellType == "s", let idx = Int(trimmed), idx >= 0, idx < sharedStrings.count {
                currentRowCells.append(sharedStrings[idx])
            } else if !trimmed.isEmpty {
                currentRowCells.append(trimmed)
            }
        } else if local == "row", !currentRowCells.isEmpty {
            rows.append(currentRowCells.joined(separator: " | "))
        }
    }
}

private final class PPTXSlideParser: NSObject, XMLParserDelegate {
    private var result = ""
    private var insideText = false

    func parse(data: Data) -> String {
        result = ""
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = elementName.components(separatedBy: ":").last ?? elementName
        if local == "t" { insideText = true }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if insideText { result += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.components(separatedBy: ":").last ?? elementName
        if local == "t" { insideText = false }
        else if local == "p", !result.hasSuffix("\n") { result += "\n" }
    }
}

// MARK: - QuickLook Native Preview Sheet
struct QuickLookItem: Identifiable, Sendable {
    let id = UUID()
    let url: URL
}

struct QuickLookPreviewSheet: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return UINavigationController(rootViewController: controller)
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        private let itemURL: URL
        init(url: URL) { self.itemURL = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            itemURL as NSURL
        }
    }
}

// MARK: - Pure Swift ZIP Extractor, Selective Reader & Repacker
enum ZIPArchiveError: LocalizedError, Sendable {
    case invalidArchive(String)
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidArchive(let msg): return "File nén/IPA không hợp lệ: \(msg)"
        case .ioFailed(let msg): return "Lỗi đọc/ghi tệp: \(msg)"
        }
    }
}

struct ZIPListEntry: Sendable {
    let path: String
    let isDirectory: Bool
    let compressedSize: UInt32
    let uncompressedSize: UInt32
}

enum ZIPArchive {
    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = raw.count
            for i in 0..<count {
                let idx = Int((crc ^ UInt32(ptr[i])) & 0xFF)
                crc = crc32Table[idx] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFFFFFF
    }

    private static func readU16LE(_ d: Data, _ off: Int) -> UInt16 {
        let b = d.startIndex + off
        return UInt16(d[b]) | (UInt16(d[b + 1]) << 8)
    }

    private static func readU32LE(_ d: Data, _ off: Int) -> UInt32 {
        let b = d.startIndex + off
        return UInt32(d[b])
            | (UInt32(d[b + 1]) << 8)
            | (UInt32(d[b + 2]) << 16)
            | (UInt32(d[b + 3]) << 24)
    }

    private static func appendU16LE(_ d: inout Data, _ v: UInt16) {
        d.append(UInt8(v & 0xFF))
        d.append(UInt8((v >> 8) & 0xFF))
    }

    private static func appendU32LE(_ d: inout Data, _ v: UInt32) {
        d.append(UInt8(v & 0xFF))
        d.append(UInt8((v >> 8) & 0xFF))
        d.append(UInt8((v >> 16) & 0xFF))
        d.append(UInt8((v >> 24) & 0xFF))
    }

    private static func decompressDeflate(_ data: Data, expectedSize: Int) -> Data? {
        if expectedSize == 0 { return Data() }
        guard !data.isEmpty else { return nil }
        let dstCapacity = max(expectedSize + 1024, 4096)
        var dst = Data(count: dstCapacity)
        let decoded: Int = dst.withUnsafeMutableBytes { dstRaw in
            data.withUnsafeBytes { srcRaw in
                guard let dstPtr = dstRaw.bindMemory(to: UInt8.self).baseAddress,
                      let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dstPtr, dstCapacity, srcPtr, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard decoded > 0 else { return nil }
        return dst.prefix(decoded)
    }

    private static func compressDeflate(_ data: Data) -> Data? {
        guard !data.isEmpty else { return Data() }
        let dstCapacity = data.count + 1024
        var dst = Data(count: dstCapacity)
        let encoded: Int = dst.withUnsafeMutableBytes { dstRaw in
            data.withUnsafeBytes { srcRaw in
                guard let dstPtr = dstRaw.bindMemory(to: UInt8.self).baseAddress,
                      let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(dstPtr, dstCapacity, srcPtr, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard encoded > 0, encoded < data.count else { return nil }
        return dst.prefix(encoded)
    }

    private struct CentralEntry {
        let name: String
        let method: UInt16
        let compressedSize: UInt32
        let uncompressedSize: UInt32
        let externalAttr: UInt32
        let localOffset: UInt32
    }

    private static func readCentralDirectory(handle: FileHandle) throws -> [CentralEntry] {
        let fileSize = try handle.seekToEnd()
        guard fileSize >= 22 else { throw ZIPArchiveError.invalidArchive("File quá nhỏ hoặc rỗng") }

        let scanLen = Int(min(fileSize, 65557))
        let scanStart = fileSize - UInt64(scanLen)
        try handle.seek(toOffset: scanStart)
        guard let tail = try handle.read(upToCount: scanLen), tail.count >= 22 else {
            throw ZIPArchiveError.ioFailed("Không đọc được cuối file")
        }

        var eocdOffset: Int?
        let base = tail.startIndex
        for i in stride(from: tail.count - 22, through: 0, by: -1) {
            if tail[base + i] == 0x50 && tail[base + i + 1] == 0x4B && tail[base + i + 2] == 0x05 && tail[base + i + 3] == 0x06 {
                let commentLen = Int(readU16LE(tail, i + 20))
                if i + 22 + commentLen == tail.count {
                    eocdOffset = i
                    break
                }
            }
        }
        guard let eocd = eocdOffset else {
            throw ZIPArchiveError.invalidArchive("Không tìm thấy cấu trúc ZIP EOCD")
        }

        let cdSizeRaw = readU32LE(tail, eocd + 12)
        let cdOffsetRaw = readU32LE(tail, eocd + 16)
        guard cdSizeRaw != 0xFFFFFFFF && cdOffsetRaw != 0xFFFFFFFF else {
            throw ZIPArchiveError.invalidArchive("Chưa hỗ trợ gói ZIP64 vượt quá 4GB")
        }

        let cdSize = Int(cdSizeRaw)
        let cdOffset = UInt64(cdOffsetRaw)
        try handle.seek(toOffset: cdOffset)
        guard let cdData = try handle.read(upToCount: cdSize), cdData.count == cdSize else {
            throw ZIPArchiveError.invalidArchive("Central Directory bị hỏng")
        }

        var entries: [CentralEntry] = []
        var pos = 0
        while pos + 46 <= cdData.count {
            let sig = readU32LE(cdData, pos)
            guard sig == 0x02014B50 else { break }
            let method = readU16LE(cdData, pos + 10)
            let compSize = readU32LE(cdData, pos + 20)
            let uncompSize = readU32LE(cdData, pos + 24)
            let nameLen = Int(readU16LE(cdData, pos + 28))
            let extraLen = Int(readU16LE(cdData, pos + 30))
            let commentLen = Int(readU16LE(cdData, pos + 32))
            let extAttr = readU32LE(cdData, pos + 38)
            let localOffset = readU32LE(cdData, pos + 42)
            let nameStart = cdData.startIndex + pos + 46
            let nameEnd = nameStart + nameLen
            guard nameEnd <= cdData.endIndex else { break }
            let name = String(data: cdData[nameStart..<nameEnd], encoding: .utf8) ?? ""
            entries.append(CentralEntry(
                name: name,
                method: method,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
                externalAttr: extAttr,
                localOffset: localOffset
            ))
            pos += 46 + nameLen + extraLen + commentLen
        }
        return entries
    }

    private static func readEntryPayload(handle: FileHandle, entry: CentralEntry) throws -> Data {
        try handle.seek(toOffset: UInt64(entry.localOffset))
        guard let localHeader = try handle.read(upToCount: 30), localHeader.count == 30 else {
            throw ZIPArchiveError.invalidArchive("Local header lỗi tại \(entry.name)")
        }
        let localNameLen = Int(readU16LE(localHeader, 26))
        let localExtraLen = Int(readU16LE(localHeader, 28))
        try handle.seek(toOffset: UInt64(entry.localOffset) + 30 + UInt64(localNameLen + localExtraLen))

        let rawData: Data = entry.compressedSize == 0
            ? Data()
            : ((try handle.read(upToCount: Int(entry.compressedSize))) ?? Data())

        if entry.method == 0 {
            return rawData
        } else if entry.method == 8 {
            guard let decoded = decompressDeflate(rawData, expectedSize: Int(entry.uncompressedSize)) else {
                throw ZIPArchiveError.invalidArchive("Giải nén lỗi tại \(entry.name)")
            }
            return decoded
        } else {
            throw ZIPArchiveError.invalidArchive("Phương thức nén \(entry.method) không hỗ trợ")
        }
    }

    static func listEntries(zipURL: URL, maxEntries: Int = 500) throws -> [ZIPListEntry] {
        let handle = try FileHandle(forReadingFrom: zipURL)
        defer { try? handle.close() }
        let entries = try readCentralDirectory(handle: handle)
        return entries.prefix(maxEntries).compactMap { e in
            guard !e.name.isEmpty, !e.name.contains(".."), !e.name.hasPrefix("__MACOSX/") else { return nil }
            return ZIPListEntry(
                path: e.name,
                isDirectory: e.name.hasSuffix("/"),
                compressedSize: e.compressedSize,
                uncompressedSize: e.uncompressedSize
            )
        }
    }

    static func readEntriesData(
        zipURL: URL,
        matching predicate: (String) -> Bool,
        maxTotalBytes: Int
    ) throws -> [String: Data] {
        let handle = try FileHandle(forReadingFrom: zipURL)
        defer { try? handle.close() }
        let entries = try readCentralDirectory(handle: handle)
        var result: [String: Data] = [:]
        var accumulated = 0

        for entry in entries {
            guard !entry.name.isEmpty,
                  !entry.name.hasSuffix("/"),
                  !entry.name.contains(".."),
                  !entry.name.hasPrefix("__MACOSX/"),
                  predicate(entry.name) else { continue }

            let expected = Int(entry.uncompressedSize)
            if accumulated + expected > maxTotalBytes { continue }
            let data = try readEntryPayload(handle: handle, entry: entry)
            if accumulated + data.count > maxTotalBytes { continue }
            accumulated += data.count
            result[entry.name] = data
        }
        return result
    }

    static func extract(ipaURL: URL, to destinationDir: URL, onProgress: (@Sendable (Double, String) -> Void)? = nil) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationDir.path) {
            try fm.removeItem(at: destinationDir)
        }
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        let handle = try FileHandle(forReadingFrom: ipaURL)
        defer { try? handle.close() }

        let entries = try readCentralDirectory(handle: handle)
        let total = max(entries.count, 1)

        for (idx, entry) in entries.enumerated() {
            try autoreleasepool {
                if idx % 25 == 0 || idx == entries.count - 1 {
                    onProgress?(Double(idx + 1) / Double(total), entry.name)
                }
                guard !entry.name.isEmpty,
                      !entry.name.contains(".."),
                      !entry.name.hasPrefix("__MACOSX/") else { return }

                let outURL = destinationDir.appendingPathComponent(entry.name)
                if entry.name.hasSuffix("/") {
                    try fm.createDirectory(at: outURL, withIntermediateDirectories: true)
                    return
                }

                try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let finalData = try readEntryPayload(handle: handle, entry: entry)
                try finalData.write(to: outURL, options: .atomic)
                let unixMode = (entry.externalAttr >> 16) & 0xFFFF
                if (unixMode & 0o111) != 0 {
                    try? fm.setAttributes([.posixPermissions: Int(unixMode & 0o777)], ofItemAtPath: outURL.path)
                }
            }
        }
    }

    private struct WrittenEntry {
        let nameData: Data
        let method: UInt16
        let crc: UInt32
        let compSize: UInt32
        let uncompSize: UInt32
        let externalAttr: UInt32
        let localOffset: UInt32
    }

    static func pack(sourceDir: URL, to outputIPA: URL, compressFiles: Bool = true, onProgress: (@Sendable (Double, String) -> Void)? = nil) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: outputIPA.path) {
            try fm.removeItem(at: outputIPA)
        }
        fm.createFile(atPath: outputIPA.path, contents: nil)

        let outHandle = try FileHandle(forWritingTo: outputIPA)
        defer { try? outHandle.close() }

        guard let enumerator = fm.enumerator(at: sourceDir, includingPropertiesForKeys: [.isDirectoryKey]) else {
            throw ZIPArchiveError.ioFailed("Không duyệt được thư mục làm việc")
        }

        let allURLs = enumerator.compactMap { $0 as? URL }
        let rootPath = sourceDir.standardizedFileURL.path
        let skipCompressExts: Set<String> = ["png", "jpg", "jpeg", "webp", "mp4", "m4a", "mp3", "ogg", "zip", "gz", "ipa", "mov", "aac"]
        var written: [WrittenEntry] = []
        var currentOffset: UInt32 = 0
        let total = max(allURLs.count, 1)

        for (idx, itemURL) in allURLs.enumerated() {
            try autoreleasepool {
                if itemURL.lastPathComponent == ".DS_Store" { return }
                let fullPath = itemURL.standardizedFileURL.path
                guard fullPath.hasPrefix(rootPath) else { return }
                var relPath = String(fullPath.dropFirst(rootPath.count))
                if relPath.hasPrefix("/") { relPath.removeFirst() }
                guard !relPath.isEmpty else { return }

                if idx % 25 == 0 || idx == allURLs.count - 1 {
                    onProgress?(Double(idx + 1) / Double(total), relPath)
                }

                let isDir = (try? itemURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                let entryName = isDir ? (relPath.hasSuffix("/") ? relPath : relPath + "/") : relPath
                let nameData = Data(entryName.utf8)

                var payload = Data()
                var method: UInt16 = 0
                var crcVal: UInt32 = 0
                var uncompSize: UInt32 = 0
                var posixMode: UInt32 = isDir ? 0o040755 : 0o100644

                if !isDir {
                    let fileData = try Data(contentsOf: itemURL)
                    uncompSize = UInt32(fileData.count)
                    crcVal = crc32(fileData)

                    let perms = (try? fm.attributesOfItem(atPath: itemURL.path)[.posixPermissions] as? Int) ?? 0o644
                    let isMachO = fileData.count >= 4 && (
                        (fileData[0] == 0xCF && fileData[1] == 0xFA && fileData[2] == 0xED && fileData[3] == 0xFE) ||
                        (fileData[0] == 0xCA && fileData[1] == 0xFE && fileData[2] == 0xBA && fileData[3] == 0xBE)
                    )
                    if isMachO || (perms & 0o111) != 0 || itemURL.pathExtension.lowercased() == "dylib" {
                        posixMode = 0o100755
                    } else {
                        posixMode = 0o100644
                    }

                    let ext = itemURL.pathExtension.lowercased()
                    if compressFiles && !skipCompressExts.contains(ext), let deflated = compressDeflate(fileData) {
                        payload = deflated
                        method = 8
                    } else {
                        payload = fileData
                        method = 0
                    }
                }

                var lfh = Data(capacity: 30 + nameData.count)
                appendU32LE(&lfh, 0x04034B50)
                appendU16LE(&lfh, 20)
                appendU16LE(&lfh, 0x0800)
                appendU16LE(&lfh, method)
                appendU16LE(&lfh, 0x0000)
                appendU16LE(&lfh, 0x5821)
                appendU32LE(&lfh, crcVal)
                appendU32LE(&lfh, UInt32(payload.count))
                appendU32LE(&lfh, uncompSize)
                appendU16LE(&lfh, UInt16(nameData.count))
                appendU16LE(&lfh, 0)
                lfh.append(nameData)

                try outHandle.write(contentsOf: lfh)
                if !payload.isEmpty {
                    try outHandle.write(contentsOf: payload)
                }

                written.append(WrittenEntry(
                    nameData: nameData,
                    method: method,
                    crc: crcVal,
                    compSize: UInt32(payload.count),
                    uncompSize: uncompSize,
                    externalAttr: posixMode << 16,
                    localOffset: currentOffset
                ))
                currentOffset &+= UInt32(lfh.count + payload.count)
            }
        }

        let cdStartOffset = currentOffset
        var cdSize: UInt32 = 0
        for item in written {
            var cdh = Data(capacity: 46 + item.nameData.count)
            appendU32LE(&cdh, 0x02014B50)
            appendU16LE(&cdh, 0x031E)
            appendU16LE(&cdh, 20)
            appendU16LE(&cdh, 0x0800)
            appendU16LE(&cdh, item.method)
            appendU16LE(&cdh, 0x0000)
            appendU16LE(&cdh, 0x5821)
            appendU32LE(&cdh, item.crc)
            appendU32LE(&cdh, item.compSize)
            appendU32LE(&cdh, item.uncompSize)
            appendU16LE(&cdh, UInt16(item.nameData.count))
            appendU16LE(&cdh, 0)
            appendU16LE(&cdh, 0)
            appendU16LE(&cdh, 0)
            appendU16LE(&cdh, 0)
            appendU32LE(&cdh, item.externalAttr)
            appendU32LE(&cdh, item.localOffset)
            cdh.append(item.nameData)
            try outHandle.write(contentsOf: cdh)
            cdSize &+= UInt32(cdh.count)
        }

        var eocd = Data(capacity: 22)
        appendU32LE(&eocd, 0x06054B50)
        appendU16LE(&eocd, 0)
        appendU16LE(&eocd, 0)
        appendU16LE(&eocd, UInt16(min(written.count, 65535)))
        appendU16LE(&eocd, UInt16(min(written.count, 65535)))
        appendU32LE(&eocd, cdSize)
        appendU32LE(&eocd, cdStartOffset)
        appendU16LE(&eocd, 0)
        try outHandle.write(contentsOf: eocd)
    }
}
// === HẾT PHẦN 1/5 ===
// ============================================================================
// TUEEHUB IPA STUDIO v7.1 — PHẦN 2/5
// Dán nối tiếp ngay sau dòng "// === HẾT PHẦN 1/5 ==="
// ============================================================================

// MARK: - Mach-O Binary Inspector, Entitlements Extractor & LC_LOAD_DYLIB Injector
struct MachOInfo: Sendable {
    let executableName: String
    let executableURL: URL
    let fileSizeBytes: Int64
    let architectures: [String]
    let isEncrypted: Bool?
    let cryptID: UInt32?
    let minOSVersion: String?
    let sdkVersion: String?
    let linkedDylibs: [String]
    let injectedDylibs: [String]
    let rpaths: [String]
    let entitlementsXML: String?
}

enum MachOInspector {
    fileprivate static func readU32LE(_ d: Data, _ off: Int) -> UInt32 {
        let b = d.startIndex + off
        return UInt32(d[b]) | (UInt32(d[b + 1]) << 8) | (UInt32(d[b + 2]) << 16) | (UInt32(d[b + 3]) << 24)
    }

    fileprivate static func readU32BE(_ d: Data, _ off: Int) -> UInt32 {
        let b = d.startIndex + off
        return (UInt32(d[b]) << 24) | (UInt32(d[b + 1]) << 16) | (UInt32(d[b + 2]) << 8) | UInt32(d[b + 3])
    }

    private static func decodeVersion(_ raw: UInt32) -> String {
        let major = (raw >> 16) & 0xFFFF
        let minor = (raw >> 8) & 0xFF
        let patch = raw & 0xFF
        return patch > 0 ? "\(major).\(minor).\(patch)" : "\(major).\(minor)"
    }

    private static func archName(cpuType: UInt32, cpuSubType: UInt32) -> String {
        let sub = cpuSubType & 0x00FFFFFF
        switch cpuType {
        case 0x0100000C: return sub == 2 ? "arm64e" : "arm64"
        case 0x01000007: return "x86_64"
        case 0x0000000C: return "armv7"
        default: return String(format: "0x%X", cpuType)
        }
    }

    private static func extractEntitlements(handle: FileHandle, sliceOffset: UInt64, dataOff: UInt32, dataSize: UInt32) -> String? {
        guard dataSize >= 20, dataSize <= 2_500_000 else { return nil }
        try? handle.seek(toOffset: sliceOffset + UInt64(dataOff))
        guard let sigData = try? handle.read(upToCount: Int(dataSize)), sigData.count >= 20 else { return nil }
        guard readU32BE(sigData, 0) == 0xFADE0CC0 else { return nil }
        let blobCount = Int(readU32BE(sigData, 8))
        for i in 0..<min(blobCount, 32) {
            let entryPos = 12 + i * 8
            guard entryPos + 8 <= sigData.count else { break }
            let blobOffset = Int(readU32BE(sigData, entryPos + 4))
            guard blobOffset >= 0, blobOffset + 8 <= sigData.count else { continue }
            let magic = readU32BE(sigData, blobOffset)
            let length = Int(readU32BE(sigData, blobOffset + 4))
            if magic == 0xFADE7171, length > 8, blobOffset + length <= sigData.count {
                let xmlStart = sigData.startIndex + blobOffset + 8
                let xmlEnd = sigData.startIndex + blobOffset + length
                if let xml = String(data: sigData[xmlStart..<xmlEnd], encoding: .utf8) {
                    return xml.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        return nil
    }

    static func inspect(binaryURL: URL) -> MachOInfo? {
        guard let handle = try? FileHandle(forReadingFrom: binaryURL) else { return nil }
        defer { try? handle.close() }
        let fileSize = Int64((try? handle.seekToEnd()) ?? 0)
        try? handle.seek(toOffset: 0)
        guard let probe = try? handle.read(upToCount: 4096), probe.count >= 32 else { return nil }

        let magicLE = readU32LE(probe, 0)
        let magicBE = readU32BE(probe, 0)

        var sliceOffsets: [UInt64] = []
        var archs: [String] = []

        if magicBE == 0xCAFEBABE {
            let nfat = Int(readU32BE(probe, 4))
            for i in 0..<min(nfat, 8) {
                let off = 8 + i * 20
                guard off + 20 <= probe.count else { break }
                let cpu = readU32BE(probe, off)
                let sub = readU32BE(probe, off + 4)
                let sliceOff = UInt64(readU32BE(probe, off + 8))
                archs.append(archName(cpuType: cpu, cpuSubType: sub))
                sliceOffsets.append(sliceOff)
            }
        } else if magicLE == 0xFEEDFACF {
            let cpu = readU32LE(probe, 4)
            let sub = readU32LE(probe, 8)
            archs.append(archName(cpuType: cpu, cpuSubType: sub))
            sliceOffsets.append(0)
        } else {
            return nil
        }

        let targetOffset = sliceOffsets.first ?? 0
        try? handle.seek(toOffset: targetOffset)
        guard let header = try? handle.read(upToCount: 32), header.count == 32 else { return nil }
        let ncmds = Int(readU32LE(header, 16))
        let sizeofcmds = Int(readU32LE(header, 20))
        let readLen = min(sizeofcmds, 1_500_000)
        guard let cmdData = try? handle.read(upToCount: readLen) else { return nil }

        var cryptID: UInt32?
        var minOS: String?
        var sdk: String?
        var dylibs: [String] = []
        var rpaths: [String] = []
        var codeSigOff: UInt32?
        var codeSigSize: UInt32?
        var pos = 0

        for _ in 0..<ncmds {
            guard pos + 8 <= cmdData.count else { break }
            let cmd = readU32LE(cmdData, pos)
            let cmdsize = Int(readU32LE(cmdData, pos + 4))
            guard cmdsize >= 8, pos + cmdsize <= cmdData.count else { break }

            if cmd == 0x2C || cmd == 0x21 {
                if pos + 20 <= cmdData.count { cryptID = readU32LE(cmdData, pos + 16) }
            } else if cmd == 0x32 {
                if pos + 20 <= cmdData.count {
                    minOS = decodeVersion(readU32LE(cmdData, pos + 12))
                    sdk = decodeVersion(readU32LE(cmdData, pos + 16))
                }
            } else if cmd == 0x1D {
                if pos + 16 <= cmdData.count {
                    codeSigOff = readU32LE(cmdData, pos + 8)
                    codeSigSize = readU32LE(cmdData, pos + 12)
                }
            } else if cmd == 0x0C || cmd == 0x80000018 || cmd == 0x8000001F || cmd == 0x20 {
                if pos + 12 <= cmdData.count {
                    let strOff = Int(readU32LE(cmdData, pos + 8))
                    if strOff < cmdsize {
                        let start = cmdData.startIndex + pos + strOff
                        let end = cmdData.startIndex + pos + cmdsize
                        let slice = cmdData[start..<end]
                        let stop = slice.firstIndex(of: 0) ?? end
                        if let s = String(data: slice[start..<stop], encoding: .utf8), !s.isEmpty {
                            dylibs.append(s)
                        }
                    }
                }
            } else if cmd == 0x8000001C {
                if pos + 12 <= cmdData.count {
                    let strOff = Int(readU32LE(cmdData, pos + 8))
                    if strOff < cmdsize {
                        let start = cmdData.startIndex + pos + strOff
                        let end = cmdData.startIndex + pos + cmdsize
                        let slice = cmdData[start..<end]
                        let stop = slice.firstIndex(of: 0) ?? end
                        if let s = String(data: slice[start..<stop], encoding: .utf8), !s.isEmpty {
                            rpaths.append(s)
                        }
                    }
                }
            }
            pos += cmdsize
        }

        let entitlements: String?
        if let off = codeSigOff, let sz = codeSigSize {
            entitlements = extractEntitlements(handle: handle, sliceOffset: targetOffset, dataOff: off, dataSize: sz)
        } else {
            entitlements = nil
        }

        let injected = dylibs.filter {
            $0.hasPrefix("@executable_path") || $0.hasPrefix("@rpath") || $0.hasPrefix("@loader_path") || $0.contains("Substrate") || $0.contains("ElleKit") || $0.contains("Cydia")
        }

        return MachOInfo(
            executableName: binaryURL.lastPathComponent,
            executableURL: binaryURL,
            fileSizeBytes: fileSize,
            architectures: archs,
            isEncrypted: cryptID.map { $0 != 0 },
            cryptID: cryptID,
            minOSVersion: minOS,
            sdkVersion: sdk,
            linkedDylibs: dylibs,
            injectedDylibs: injected,
            rpaths: rpaths,
            entitlementsXML: entitlements
        )
    }
}

enum MachODylibInjector {
    private static func appendU32LE(_ d: inout Data, _ v: UInt32) {
        d.append(UInt8(v & 0xFF))
        d.append(UInt8((v >> 8) & 0xFF))
        d.append(UInt8((v >> 16) & 0xFF))
        d.append(UInt8((v >> 24) & 0xFF))
    }

    static func inject(dylibSourceURL: URL, into appBundleURL: URL, executableName: String, weakLoad: Bool = false) throws -> String {
        guard dylibSourceURL.pathExtension.lowercased() == "dylib" else {
            throw ZIPArchiveError.ioFailed("Vui lòng chọn đúng file đuôi .dylib")
        }

        let fm = FileManager.default
        let frameworksDir = appBundleURL.appendingPathComponent("Frameworks", isDirectory: true)
        try fm.createDirectory(at: frameworksDir, withIntermediateDirectories: true)

        let dylibName = dylibSourceURL.lastPathComponent
        let destDylibURL = frameworksDir.appendingPathComponent(dylibName)
        if fm.fileExists(atPath: destDylibURL.path) {
            try fm.removeItem(at: destDylibURL)
        }
        try fm.copyItem(at: dylibSourceURL, to: destDylibURL)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destDylibURL.path)

        let loadPath = "@executable_path/Frameworks/\(dylibName)"
        let execURL = appBundleURL.appendingPathComponent(executableName)
        let handle = try FileHandle(forUpdating: execURL)
        defer { try? handle.close() }

        try handle.seek(toOffset: 0)
        guard let probe = try handle.read(upToCount: 4096), probe.count >= 32 else {
            throw ZIPArchiveError.ioFailed("Không đọc được header Mach-O")
        }

        let magicLE = MachOInspector.readU32LE(probe, 0)
        let magicBE = MachOInspector.readU32BE(probe, 0)
        var sliceOffsets: [UInt64] = []

        if magicBE == 0xCAFEBABE {
            let nfat = Int(MachOInspector.readU32BE(probe, 4))
            for i in 0..<min(nfat, 8) {
                let off = 8 + i * 20
                guard off + 20 <= probe.count else { break }
                sliceOffsets.append(UInt64(MachOInspector.readU32BE(probe, off + 8)))
            }
        } else if magicLE == 0xFEEDFACF {
            sliceOffsets.append(0)
        } else {
            throw ZIPArchiveError.ioFailed("Binary không phải định dạng Mach-O 64-bit")
        }

        let pathBytes = Data(loadPath.utf8)
        let rawCmdSize = 24 + pathBytes.count + 1
        let alignedCmdSize = ((rawCmdSize + 7) / 8) * 8

        var newCmd = Data(capacity: alignedCmdSize)
        appendU32LE(&newCmd, weakLoad ? 0x80000018 : 0x0C)
        appendU32LE(&newCmd, UInt32(alignedCmdSize))
        appendU32LE(&newCmd, 24)
        appendU32LE(&newCmd, 2)
        appendU32LE(&newCmd, 0x00010000)
        appendU32LE(&newCmd, 0x00010000)
        newCmd.append(pathBytes)
        while newCmd.count < alignedCmdSize { newCmd.append(0) }

        var modifiedSlices = 0
        for sliceOffset in sliceOffsets {
            try handle.seek(toOffset: sliceOffset)
            guard let header = try handle.read(upToCount: 32), header.count == 32 else { continue }
            guard MachOInspector.readU32LE(header, 0) == 0xFEEDFACF else { continue }

            let ncmds = MachOInspector.readU32LE(header, 16)
            let sizeofcmds = MachOInspector.readU32LE(header, 20)
            guard let cmdData = try handle.read(upToCount: Int(sizeofcmds)), cmdData.count == Int(sizeofcmds) else {
                throw ZIPArchiveError.ioFailed("Không đọc được bảng Load Commands")
            }

            var pos = 0
            var alreadyLoaded = false
            var minSectionOffset = UInt32.max

            for _ in 0..<Int(ncmds) {
                guard pos + 8 <= cmdData.count else { break }
                let cmd = MachOInspector.readU32LE(cmdData, pos)
                let cmdsize = Int(MachOInspector.readU32LE(cmdData, pos + 4))
                guard cmdsize >= 8, pos + cmdsize <= cmdData.count else { break }

                if cmd == 0x0C || cmd == 0x80000018 || cmd == 0x8000001F || cmd == 0x20 {
                    let strOff = Int(MachOInspector.readU32LE(cmdData, pos + 8))
                    if strOff < cmdsize {
                        let start = cmdData.startIndex + pos + strOff
                        let end = cmdData.startIndex + pos + cmdsize
                        let slice = cmdData[start..<end]
                        let stop = slice.firstIndex(of: 0) ?? end
                        if let existing = String(data: slice[start..<stop], encoding: .utf8), existing == loadPath {
                            alreadyLoaded = true
                        }
                    }
                } else if cmd == 0x19 && cmdsize >= 72 {
                    let nsects = Int(MachOInspector.readU32LE(cmdData, pos + 64))
                    for s in 0..<nsects {
                        let sectPos = pos + 72 + s * 80
                        guard sectPos + 52 <= pos + cmdsize else { break }
                        let fileOff = MachOInspector.readU32LE(cmdData, sectPos + 48)
                        if fileOff > 0 && fileOff < minSectionOffset {
                            minSectionOffset = fileOff
                        }
                    }
                }
                pos += cmdsize
            }

            if alreadyLoaded { continue }

            let endOfCmds = 32 + Int(sizeofcmds)
            guard minSectionOffset == UInt32.max || endOfCmds + alignedCmdSize <= Int(minSectionOffset) else {
                throw ZIPArchiveError.ioFailed("Không đủ khoảng trống header Mach-O để chèn \(dylibName)")
            }

            try handle.seek(toOffset: sliceOffset + UInt64(endOfCmds))
            try handle.write(contentsOf: newCmd)

            var updatedCounts = Data(capacity: 8)
            appendU32LE(&updatedCounts, ncmds + 1)
            appendU32LE(&updatedCounts, sizeofcmds + UInt32(alignedCmdSize))
            try handle.seek(toOffset: sliceOffset + 16)
            try handle.write(contentsOf: updatedCounts)
            modifiedSlices += 1
        }

        let sigDir = appBundleURL.appendingPathComponent("_CodeSignature")
        if fm.fileExists(atPath: sigDir.path) {
            try? fm.removeItem(at: sigDir)
        }

        return modifiedSlices > 0
            ? "Đã inject \(dylibName) (\(weakLoad ? "Weak" : "Load")) vào Mach-O"
            : "Đã cập nhật \(dylibName) (lệnh load đã tồn tại sẵn)"
    }
}

enum BinaryStringsScanner {
    static func scanURLs(binaryURL: URL, maxResults: Int = 150) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: binaryURL) else { return [] }
        defer { try? handle.close() }

        let ignoredSubstrings = [
            "apple.com/DTDs", "w3.org/2000", "w3.org/1999", "ns.adobe.com",
            "schemas.openxmlformats", "purl.org/dc", "xml.org/sax"
        ]
        var results: [String] = []
        var seen: Set<String> = []
        var buffer: [UInt8] = []
        buffer.reserveCapacity(256)

        let chunkSize = 512 * 1024
        let maxBytesToScan = 64 * 1024 * 1024
        var scanned = 0

        func flushBuffer() {
            guard buffer.count >= 12 && buffer.count <= 260 else {
                buffer.removeAll(keepingCapacity: true)
                return
            }
            if let s = String(bytes: buffer, encoding: .ascii),
               let range = s.range(of: "https://") ?? s.range(of: "http://") {
                var candidate = String(s[range.lowerBound...])
                let stopChars = CharacterSet(charactersIn: " \"'<>\\)}\n\r\t")
                if let stop = candidate.rangeOfCharacter(from: stopChars) {
                    candidate = String(candidate[..<stop.lowerBound])
                }
                if candidate.count >= 12,
                   candidate.contains("."),
                   !ignoredSubstrings.contains(where: { candidate.contains($0) }),
                   !seen.contains(candidate) {
                    seen.insert(candidate)
                    results.append(candidate)
                }
            }
            buffer.removeAll(keepingCapacity: true)
        }

        while scanned < maxBytesToScan && results.count < maxResults {
            guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
            scanned += chunk.count
            chunk.withUnsafeBytes { raw in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                for i in 0..<raw.count {
                    let b = ptr[i]
                    if b >= 33 && b <= 126 {
                        if buffer.count < 260 { buffer.append(b) }
                    } else if !buffer.isEmpty {
                        flushBuffer()
                        if results.count >= maxResults { break }
                    }
                }
            }
        }
        flushBuffer()
        return results
    }
}

// MARK: - Plist, Provision, URL Schemes, Localization & Icon Helpers
enum PlistHelper {
    static func readDict(url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        return obj
    }

    static func writeDict(_ dict: [String: Any], to url: URL) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        try data.write(to: url, options: .atomic)
    }

    static func plistToXMLString(url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let xmlData = try? PropertyListSerialization.data(fromPropertyList: obj, format: .xml, options: 0) else {
            return nil
        }
        return String(data: xmlData, encoding: .utf8)
    }

    static func validateAndSaveXMLPlist(_ xml: String, to url: URL) throws {
        let data = Data(xml.utf8)
        _ = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        try data.write(to: url, options: .atomic)
    }

    static func extractURLSchemes(from infoPlistURL: URL) -> [String] {
        guard let dict = readDict(url: infoPlistURL),
              let urlTypes = dict["CFBundleURLTypes"] as? [[String: Any]] else {
            return []
        }
        var schemes: [String] = []
        for item in urlTypes {
            if let list = item["CFBundleURLSchemes"] as? [String] {
                for s in list where !schemes.contains(s) {
                    schemes.append(s)
                }
            }
        }
        return schemes
    }

    static func parseEmbeddedProvisionSummary(appBundleURL: URL) -> String? {
        let provURL = appBundleURL.appendingPathComponent("embedded.mobileprovision")
        guard let data = try? Data(contentsOf: provURL),
              let parsed = try? CertificateValidator.parseMobileProvision(data: data) else {
            return nil
        }
        let exp = parsed.expirationDate?.formatted(date: .abbreviated, time: .omitted) ?? "N/A"
        return "\(parsed.teamName) (\(parsed.teamIdentifier)) • \(parsed.profileType.rawValue) • Hết hạn: \(exp)"
    }
}

enum LocalizationCleaner {
    static let keepSet: Set<String> = [
        "base.lproj", "en.lproj", "en-us.lproj", "en_us.lproj",
        "vi.lproj", "vi-vn.lproj", "vi_vn.lproj"
    ]

    static func removableURLs(in appBundleURL: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: appBundleURL, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return items.filter { url in
            let lower = url.lastPathComponent.lowercased()
            return lower.hasSuffix(".lproj") && !keepSet.contains(lower)
        }
    }

    static func folderSize(_ url: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var sum: Int64 = 0
        for case let file as URL in e {
            sum += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return sum
    }
}

enum AppIconBatchReplacer {
    static func replaceAllIcons(in appBundleURL: URL, with sourceImageURL: URL) throws -> Int {
        guard let rawData = try? Data(contentsOf: sourceImageURL),
              let sourceImage = UIImage(data: rawData) else {
            throw ZIPArchiveError.ioFailed("Không đọc được file ảnh bạn chọn")
        }

        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: appBundleURL, includingPropertiesForKeys: nil)) ?? []
        let iconFiles = items.filter {
            $0.pathExtension.lowercased() == "png" && $0.lastPathComponent.lowercased().contains("icon")
        }

        var replacedCount = 0
        for fileURL in iconFiles {
            var targetPxW: CGFloat = 180
            var targetPxH: CGFloat = 180
            if let existing = UIImage(contentsOfFile: fileURL.path) {
                let w = existing.size.width * existing.scale
                let h = existing.size.height * existing.scale
                if w >= 20 && h >= 20 {
                    targetPxW = w
                    targetPxH = h
                }
            }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1.0
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: targetPxW, height: targetPxH), format: format)
            let resized = renderer.image { _ in
                sourceImage.draw(in: CGRect(x: 0, y: 0, width: targetPxW, height: targetPxH))
            }
            if let png = resized.pngData() {
                try png.write(to: fileURL, options: .atomic)
                replacedCount += 1
            }
        }
        return replacedCount
    }
}

// MARK: - AI Provider & Config Models
enum GeminiEndpointMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "Tự động"
    case vertex = "Vertex AI (aiplatform)"
    case aiStudio = "AI Studio (generativelanguage)"

    var id: String { rawValue }
}

enum AIProvider: String, CaseIterable, Identifiable, Codable, Sendable {
    case gemini = "Google Gemini"
    case openrouter = "OpenRouter (Free / All)"
    case groq = "Groq (Siêu nhanh)"
    case openai = "OpenAI"
    case claude = "Anthropic Claude"
    case deepseek = "DeepSeek"
    case grok = "xAI Grok"
    case custom = "Custom OpenAI API"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .gemini: return "sparkles"
        case .openrouter: return "network"
        case .groq: return "bolt.fill"
        case .openai: return "brain.head.profile"
        case .claude: return "cpu"
        case .deepseek: return "magnifyingglass.circle"
        case .grok: return "flame.fill"
        case .custom: return "server.rack"
        }
    }

    var defaultEndpoint: String {
        switch self {
        case .gemini: return "https://aiplatform.googleapis.com/v1/publishers/google/models"
        case .openrouter: return "https://openrouter.ai/api/v1/chat/completions"
        case .groq: return "https://api.groq.com/openai/v1/chat/completions"
        case .openai: return "https://api.openai.com/v1/chat/completions"
        case .claude: return "https://api.anthropic.com/v1/messages"
        case .deepseek: return "https://api.deepseek.com/chat/completions"
        case .grok: return "https://api.x.ai/v1/chat/completions"
        case .custom: return "https://api.openai.com/v1/chat/completions"
        }
    }

    var presetModels: [String] {
        switch self {
        case .gemini:
            return ["gemini-2.5-flash", "gemini-2.5-pro", "gemini-2.0-flash"]
        case .openrouter:
            return [
                "google/gemma-3-27b-it:free",
                "deepseek/deepseek-r1-0528:free",
                "meta-llama/llama-3.3-70b-instruct:free",
                "google/gemini-2.5-flash"
            ]
        case .groq:
            return ["llama-3.3-70b-versatile", "llama-3.1-8b-instant", "openai/gpt-oss-120b"]
        case .openai:
            return ["gpt-4.1-mini", "gpt-4.1", "gpt-4o", "o4-mini"]
        case .claude:
            return ["claude-sonnet-4-20250514", "claude-3-5-haiku-latest"]
        case .deepseek:
            return ["deepseek-chat", "deepseek-reasoner"]
        case .grok:
            return ["grok-3-mini", "grok-3"]
        case .custom:
            return ["gpt-4o", "claude-sonnet-4", "gemini-2.5-flash"]
        }
    }

    var keyPlaceholder: String {
        switch self {
        case .gemini: return "AIza... hoặc AQ.Ab8RN..."
        case .openrouter: return "sk-or-v1-..."
        case .groq: return "gsk_..."
        case .openai: return "sk-proj-..."
        case .claude: return "sk-ant-..."
        case .deepseek: return "sk-..."
        case .grok: return "xai-..."
        case .custom: return "Bearer API Key..."
        }
    }

    static func detectProvider(fromKey key: String) -> AIProvider? {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if k.hasPrefix("sk-or-v1-") { return .openrouter }
        if k.hasPrefix("sk-ant-") { return .claude }
        if k.hasPrefix("gsk_") { return .groq }
        if k.hasPrefix("xai-") { return .grok }
        if k.hasPrefix("AIza") || k.hasPrefix("AQ.") { return .gemini }
        if k.hasPrefix("sk-proj-") { return .openai }
        return nil
    }
}

enum AIContextDepth: String, CaseIterable, Identifiable, Sendable {
    case fast = "Nhanh"
    case deep = "Sâu"

    var id: String { rawValue }
}

struct AIImagePayload: Sendable {
    let mimeType: String
    let base64: String
}

struct AIChatTurn: Sendable {
    let isUser: Bool
    let text: String
    let images: [AIImagePayload]

    init(isUser: Bool, text: String, images: [AIImagePayload] = []) {
        self.isUser = isUser
        self.text = text
        self.images = images
    }
}

struct ModelScanResult: Sendable {
    let models: [String]
    let recommendedFast: String
    let recommendedDeep: String
    let endpointNote: String?
}

struct AIPatchAction: Codable, Identifiable, Sendable {
    var id: String { "\(type)|\(key ?? "")|\(path ?? "")|\(value ?? "")|\(find ?? "")" }
    let type: String
    let key: String?
    let value: String?
    let valueType: String?
    let path: String?
    let content: String?
    let find: String?
    let replace: String?
    let note: String?

    var displayTitle: String {
        switch type {
        case "set_plist": return "Sửa Info.plist: \(key ?? "?") = \(value ?? "")"
        case "delete_plist": return "Xóa key Info.plist: \(key ?? "?")"
        case "patch_plist_file": return "Sửa Plist \(path ?? ""): \(key ?? "?") = \(value ?? "")"
        case "delete_path": return "Xóa tệp/thư mục: \(path ?? "?")"
        case "write_text_file": return "Ghi tệp: \(path ?? "?")"
        case "replace_in_file": return "Thay chuỗi trong \(path ?? "?")"
        default: return note ?? type
        }
    }
}

struct AIPatchEnvelope: Codable, Sendable {
    let summary: String?
    let actions: [AIPatchAction]
}

struct AIModPreset: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let icon: String
    let prompt: String

    static let defaults: [AIModPreset] = [
        AIModPreset(
            title: "Tối ưu Sideload toàn diện",
            icon: "wand.and.stars",
            prompt: "Tạo gói ipa_patch tối ưu hoàn chỉnh để sideload mượt: bật UIFileSharingEnabled, LSSupportsOpeningDocumentsInPlace, gỡ UISupportedDevices và xóa PlugIns/Watch/_CodeSignature."
        ),
        AIModPreset(
            title: "Nhân bản App (Clone + Schemes)",
            icon: "doc.on.doc",
            prompt: "Tạo gói ipa_patch nhân bản ứng dụng để cài song song với bản gốc: thêm hậu tố .clone vào CFBundleIdentifier và Clone vào tên hiển thị."
        ),
        AIModPreset(
            title: "Hạ MinimumOSVersion & Mở iPad",
            icon: "ipad.and.iphone",
            prompt: "Tạo gói ipa_patch hạ MinimumOSVersion xuống 14.0 và bật hỗ trợ đầy đủ màn hình iPad (UIDeviceFamily = 1, 2 và UIRequiresFullScreen = false)."
        ),
        AIModPreset(
            title: "Bỏ qua ép cập nhật (v99.9.9)",
            icon: "arrow.up.forward.circle",
            prompt: "Tạo gói ipa_patch đặt CFBundleShortVersionString thành 99.9.9 và CFBundleVersion thành 99999 để vượt thông báo bắt buộc cập nhật."
        ),
        AIModPreset(
            title: "Kiểm toán bảo mật & Mach-O",
            icon: "shield.lefthalf.filled",
            prompt: "Phân tích kỹ kiến trúc Mach-O, trạng thái FairPlay, các thư viện nhúng, Entitlements và liệt kê rủi ro hoặc điểm cần lưu ý khi ký lại bằng chứng chỉ .p12."
        )
    ]
}

// MARK: - Stream Chunk Coalescer (~55ms UI Batching)
actor StreamChunkCoalescer {
    private(set) var hasReceivedAnyChunk = false
    private var buffer = ""
    private var flushTask: Task<Void, Never>?
    private let intervalNanoseconds: UInt64
    private let onBatch: @Sendable (String) async -> Void

    init(intervalMilliseconds: UInt64 = 55, onBatch: @escaping @Sendable (String) async -> Void) {
        self.intervalNanoseconds = intervalMilliseconds * 1_000_000
        self.onBatch = onBatch
    }

    func append(_ chunk: String) {
        guard !chunk.isEmpty else { return }
        hasReceivedAnyChunk = true
        buffer += chunk
        if flushTask == nil {
            flushTask = Task {
                try? await Task.sleep(nanoseconds: intervalNanoseconds)
                await self.flushNow()
            }
        }
    }

    func flushNow() async {
        flushTask?.cancel()
        flushTask = nil
        guard !buffer.isEmpty else { return }
        let out = buffer
        buffer = ""
        await onBatch(out)
    }

    func clear() {
        flushTask?.cancel()
        flushTask = nil
        buffer = ""
    }
}

// MARK: - High-Speed Resilient AI Networking Client (v7.1)
enum AIClient {
    private static let streamSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 35
        cfg.timeoutIntervalForResource = 200
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: cfg)
    }()

    private static let scanSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 25
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private static let retryDelaysSeconds: [Double] = [1.0, 2.5]

    private static func isRetryable(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            let retryableURLCodes: Set<Int> = [
                NSURLErrorTimedOut,
                NSURLErrorNetworkConnectionLost,
                NSURLErrorCannotConnectToHost,
                NSURLErrorCannotFindHost,
                NSURLErrorDNSLookupFailed,
                NSURLErrorNotConnectedToInternet
            ]
            return retryableURLCodes.contains(ns.code)
        }
        return ns.code == 429 || (500...599).contains(ns.code)
    }

    private static func sanitizeAlternatingTurns(_ history: [AIChatTurn]) -> [AIChatTurn] {
        var cleaned: [AIChatTurn] = []
        for turn in history {
            let t = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty || !turn.images.isEmpty else { continue }
            if cleaned.isEmpty && !turn.isUser { continue }
            if let last = cleaned.last, last.isUser == turn.isUser {
                let mergedText = [last.text, t].filter { !$0.isEmpty }.joined(separator: "\n\n")
                cleaned[cleaned.count - 1] = AIChatTurn(
                    isUser: last.isUser,
                    text: mergedText,
                    images: last.images + turn.images
                )
            } else {
                cleaned.append(AIChatTurn(isUser: turn.isUser, text: t, images: turn.images))
            }
        }
        return cleaned
    }

    static func send(
        provider: AIProvider,
        model: String,
        apiKey: String,
        geminiMode: GeminiEndpointMode,
        customEndpoint: String,
        depth: AIContextDepth,
        useStreaming: Bool,
        systemPrompt: String,
        history: [AIChatTurn],
        onRetryStatus: (@Sendable (Int, Int) async -> Void)? = nil,
        onBatchChunk: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else {
            throw NSError(
                domain: "AIClient",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "Chưa gắn API Key cho \(provider.rawValue). Bấm vào nút Model phía trên để dán key."]
            )
        }

        let maxRetries = retryDelaysSeconds.count
        var lastError: Error?

        for attempt in 0...maxRetries {
            try Task.checkCancellation()
            let coalescer = StreamChunkCoalescer(intervalMilliseconds: 55, onBatch: onBatchChunk)

            do {
                let rawSend: () async throws -> String = {
                    switch provider {
                    case .gemini:
                        return try await callGemini(
                            model: model,
                            apiKey: cleanKey,
                            mode: geminiMode,
                            depth: depth,
                            useStreaming: useStreaming,
                            systemPrompt: systemPrompt,
                            history: history
                        ) { piece in
                            await coalescer.append(piece)
                        }
                    case .claude:
                        return try await callClaude(
                            model: model,
                            apiKey: cleanKey,
                            depth: depth,
                            useStreaming: useStreaming,
                            systemPrompt: systemPrompt,
                            history: history
                        ) { piece in
                            await coalescer.append(piece)
                        }
                    case .openrouter, .groq, .openai, .deepseek, .grok, .custom:
                        let customClean = customEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
                        let endpoint = (provider == .custom && !customClean.isEmpty) ? customClean : provider.defaultEndpoint
                        return try await callOpenAI(
                            endpoint: endpoint,
                            model: model,
                            apiKey: cleanKey,
                            depth: depth,
                            useStreaming: useStreaming,
                            systemPrompt: systemPrompt,
                            history: history
                        ) { piece in
                            await coalescer.append(piece)
                        }
                    }
                }

                let fullText = try await rawSend()
                await coalescer.flushNow()
                return fullText
            } catch {
                await coalescer.clear()
                lastError = error
                if Task.isCancelled || error is CancellationError {
                    throw CancellationError()
                }
                let emitted = await coalescer.hasReceivedAnyChunk
                let canRetry = attempt < maxRetries && !emitted && isRetryable(error)
                if canRetry {
                    await onRetryStatus?(attempt + 1, maxRetries)
                    let delay = retryDelaysSeconds[attempt]
                    try await Task.sleep(for: .seconds(delay))
                    continue
                }
                throw enrichError(error)
            }
        }

        throw enrichError(lastError ?? NSError(
            domain: "AIClient",
            code: 500,
            userInfo: [NSLocalizedDescriptionKey: "Không nhận được phản hồi từ máy chủ AI."]
        ))
    }

    private static func callGemini(
        model: String,
        apiKey: String,
        mode: GeminiEndpointMode,
        depth: AIContextDepth,
        useStreaming: Bool,
        systemPrompt: String,
        history: [AIChatTurn],
        onChunk: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let encodedModel = cleanModel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanModel
        let methodAction = useStreaming ? "streamGenerateContent" : "generateContent"

        let vertexBase = "https://aiplatform.googleapis.com/v1/publishers/google/models/\(encodedModel):\(methodAction)"
        let aiStudioBase = "https://generativelanguage.googleapis.com/v1beta/models/\(encodedModel):\(methodAction)"

        let candidateBases: [String]
        switch mode {
        case .vertex: candidateBases = [vertexBase]
        case .aiStudio: candidateBases = [aiStudioBase]
        case .auto: candidateBases = apiKey.hasPrefix("AQ.") ? [vertexBase, aiStudioBase] : [aiStudioBase, vertexBase]
        }

        let safeHistory = sanitizeAlternatingTurns(history)
        let contents: [[String: Any]] = safeHistory.map { turn in
            var parts: [[String: Any]] = []
            if !turn.text.isEmpty {
                parts.append(["text": turn.text])
            }
            for img in turn.images {
                parts.append([
                    "inlineData": [
                        "mimeType": img.mimeType,
                        "data": img.base64
                    ]
                ])
            }
            return ["role": turn.isUser ? "user" : "model", "parts": parts]
        }

        let maxTokens = depth == .deep ? 4096 : 2048
        let plainBody = try JSONSerialization.data(withJSONObject: [
            "systemInstruction": ["parts": [["text": systemPrompt]]],
            "contents": contents,
            "generationConfig": [
                "temperature": depth == .deep ? 0.25 : 0.2,
                "maxOutputTokens": maxTokens
            ]
        ] as [String: Any])

        let bodies: [Data]
        if depth == .fast {
            let fastBody = try JSONSerialization.data(withJSONObject: [
                "systemInstruction": ["parts": [["text": systemPrompt]]],
                "contents": contents,
                "generationConfig": [
                    "temperature": 0.2,
                    "maxOutputTokens": maxTokens,
                    "thinkingConfig": ["thinkingBudget": 0]
                ]
            ] as [String: Any])
            bodies = [fastBody, plainBody]
        } else {
            bodies = [plainBody]
        }

        var lastError: Error?
        for (baseIdx, baseStr) in candidateBases.enumerated() {
            guard var comps = URLComponents(string: baseStr) else { continue }
            var qItems = [URLQueryItem(name: "key", value: apiKey)]
            if useStreaming { qItems.insert(URLQueryItem(name: "alt", value: "sse"), at: 0) }
            comps.queryItems = qItems
            guard let url = comps.url else { continue }

            for (bodyIdx, payload) in bodies.enumerated() {
                try Task.checkCancellation()
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 35
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = payload

                do {
                    if useStreaming {
                        let (bytes, response) = try await streamSession.bytes(for: req)
                        try await validateStreamHTTP(response: response, bytes: bytes)
                        var accumulated = ""
                        for try await line in bytes.lines {
                            if Task.isCancelled { throw CancellationError() }
                            guard line.hasPrefix("data:") else { continue }
                            let jsonStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                            guard !jsonStr.isEmpty, jsonStr != "[DONE]",
                                  let data = jsonStr.data(using: .utf8),
                                  let text = extractGeminiText(from: data), !text.isEmpty else { continue }
                            accumulated += text
                            await onChunk(text)
                        }
                        if accumulated.isEmpty && !Task.isCancelled {
                            throw NSError(domain: "AIClient", code: 500, userInfo: [NSLocalizedDescriptionKey: "Máy chủ Gemini không trả về nội dung."])
                        }
                        return accumulated
                    } else {
                        let (data, response) = try await streamSession.data(for: req)
                        try validateDataHTTP(response: response, data: data)
                        let text = extractGeminiText(from: data) ?? ""
                        if !text.isEmpty { await onChunk(text) }
                        return text
                    }
                } catch {
                    if error is CancellationError || Task.isCancelled { throw CancellationError() }
                    lastError = error
                    let code = (error as NSError).code
                    if code == 400 && bodyIdx + 1 < bodies.count { continue }
                    break
                }
            }

            let code = (lastError as NSError?)?.code ?? 0
            let canTryNextBase = (baseIdx + 1 < candidateBases.count) && (code == 403 || code == 401 || code == 404 || code == 400)
            if canTryNextBase && !Task.isCancelled { continue }
            break
        }

        throw lastError ?? NSError(domain: "AIClient", code: 500, userInfo: [NSLocalizedDescriptionKey: "Không kết nối được Google Gemini API."])
    }

    private static func extractGeminiText(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else { return nil }
        var out = ""
        for part in parts {
            if (part["thought"] as? Bool) == true { continue }
            if let piece = part["text"] as? String { out += piece }
        }
        return out
    }

    private static func callClaude(
        model: String,
        apiKey: String,
        depth: AIContextDepth,
        useStreaming: Bool,
        systemPrompt: String,
        history: [AIChatTurn],
        onChunk: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        guard let url = URL(string: AIProvider.claude.defaultEndpoint) else {
            throw NSError(domain: "AIClient", code: 400, userInfo: [NSLocalizedDescriptionKey: "URL Claude không hợp lệ."])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 35
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        let safeHistory = sanitizeAlternatingTurns(history)
        let messages: [[String: Any]] = safeHistory.map { turn in
            if turn.images.isEmpty {
                return ["role": turn.isUser ? "user" : "assistant", "content": turn.text]
            }
            var blocks: [[String: Any]] = turn.images.map { img in
                [
                    "type": "image",
                    "source": [
                        "type": "base64",
                        "media_type": img.mimeType,
                        "data": img.base64
                    ]
                ]
            }
            if !turn.text.isEmpty {
                blocks.append(["type": "text", "text": turn.text])
            }
            return ["role": turn.isUser ? "user" : "assistant", "content": blocks]
        }

        let body: [String: Any] = [
            "model": model,
            "max_tokens": depth == .deep ? 4096 : 2048,
            "stream": useStreaming,
            "system": systemPrompt,
            "messages": messages
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        if useStreaming {
            let (bytes, response) = try await streamSession.bytes(for: req)
            try await validateStreamHTTP(response: response, bytes: bytes)
            var accumulated = ""
            for try await line in bytes.lines {
                if Task.isCancelled { throw CancellationError() }
                guard line.hasPrefix("data:") else { continue }
                let jsonStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                guard let data = jsonStr.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (json["type"] as? String) == "content_block_delta",
                      let delta = json["delta"] as? [String: Any],
                      let piece = delta["text"] as? String, !piece.isEmpty else { continue }
                accumulated += piece
                await onChunk(piece)
            }
            return accumulated
        } else {
            let (data, response) = try await streamSession.data(for: req)
            try validateDataHTTP(response: response, data: data)
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let content = json["content"] as? [[String: Any]] {
                let text = content.compactMap { $0["text"] as? String }.joined()
                if !text.isEmpty { await onChunk(text) }
                return text
            }
            return ""
        }
    }

    private static func callOpenAI(
        endpoint: String,
        model: String,
        apiKey: String,
        depth: AIContextDepth,
        useStreaming: Bool,
        systemPrompt: String,
        history: [AIChatTurn],
        onChunk: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        guard let url = URL(string: endpoint) else {
            throw NSError(domain: "AIClient", code: 400, userInfo: [NSLocalizedDescriptionKey: "Endpoint API không hợp lệ."])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 35
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        var messages: [[String: Any]] = [["role": "system", "content": systemPrompt]]
        for turn in sanitizeAlternatingTurns(history) {
            if turn.images.isEmpty {
                messages.append(["role": turn.isUser ? "user" : "assistant", "content": turn.text])
            } else {
                var parts: [[String: Any]] = []
                if !turn.text.isEmpty {
                    parts.append(["type": "text", "text": turn.text])
                }
                for img in turn.images {
                    parts.append([
                        "type": "image_url",
                        "image_url": ["url": "data:\(img.mimeType);base64,\(img.base64)"]
                    ])
                }
                messages.append(["role": turn.isUser ? "user" : "assistant", "content": parts])
            }
        }

        let body: [String: Any] = [
            "model": model,
            "stream": useStreaming,
            "messages": messages,
            "temperature": depth == .deep ? 0.25 : 0.2
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        if useStreaming {
            let (bytes, response) = try await streamSession.bytes(for: req)
            try await validateStreamHTTP(response: response, bytes: bytes)
            var accumulated = ""
            for try await line in bytes.lines {
                if Task.isCancelled { throw CancellationError() }
                guard line.hasPrefix("data:") else { continue }
                let jsonStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                guard !jsonStr.isEmpty, jsonStr != "[DONE]",
                      let data = jsonStr.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let choices = json["choices"] as? [[String: Any]],
                      let delta = choices.first?["delta"] as? [String: Any],
                      let piece = delta["content"] as? String, !piece.isEmpty else { continue }
                accumulated += piece
                await onChunk(piece)
            }
            return accumulated
        } else {
            let (data, response) = try await streamSession.data(for: req)
            try validateDataHTTP(response: response, data: data)
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let choices = json["choices"] as? [[String: Any]],
               let msg = choices.first?["message"] as? [String: Any],
               let text = msg["content"] as? String {
                if !text.isEmpty { await onChunk(text) }
                return text
            }
            return ""
        }
    }

    static func scanModels(
        provider: AIProvider,
        apiKey: String,
        geminiMode: GeminiEndpointMode,
        customEndpoint: String
    ) async throws -> ModelScanResult {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else {
            throw NSError(domain: "AIClient", code: 401, userInfo: [NSLocalizedDescriptionKey: "Hãy dán API Key trước khi quét."])
        }

        if provider == .gemini {
            let vertexBase = "https://aiplatform.googleapis.com/v1/publishers/google/models"
            let aiStudioBase = "https://generativelanguage.googleapis.com/v1beta/models"
            let candidates: [(base: String, label: String)]
            switch geminiMode {
            case .vertex: candidates = [(vertexBase, "Vertex AI")]
            case .aiStudio: candidates = [(aiStudioBase, "AI Studio")]
            case .auto:
                candidates = cleanKey.hasPrefix("AQ.")
                    ? [(vertexBase, "Vertex AI"), (aiStudioBase, "AI Studio")]
                    : [(aiStudioBase, "AI Studio"), (vertexBase, "Vertex AI")]
            }

            var lastErr: Error?
            for candidate in candidates {
                try Task.checkCancellation()
                guard var comps = URLComponents(string: candidate.base) else { continue }
                comps.queryItems = [URLQueryItem(name: "key", value: cleanKey)]
                guard let url = comps.url else { continue }

                do {
                    var req = URLRequest(url: url)
                    req.timeoutInterval = 15
                    let (data, response) = try await scanSession.data(for: req)
                    try validateDataHTTP(response: response, data: data)
                    if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let models = json["models"] as? [[String: Any]] {
                        let rawNames = models.compactMap { item -> String? in
                            guard let raw = item["name"] as? String else { return nil }
                            if let methods = item["supportedGenerationMethods"] as? [String],
                               !methods.contains("generateContent") {
                                return nil
                            }
                            return raw.components(separatedBy: "/").last
                        }
                        let filtered = filterChatModels(rawNames, provider: .gemini)
                        if !filtered.isEmpty {
                            let picked = pickFastAndDeep(from: filtered, provider: .gemini)
                            return ModelScanResult(
                                models: filtered,
                                recommendedFast: picked.fast,
                                recommendedDeep: picked.deep,
                                endpointNote: candidate.label
                            )
                        }
                    }
                } catch {
                    if error is CancellationError { throw error }
                    lastErr = error
                }
            }
            throw enrichError(lastErr ?? NSError(domain: "AIClient", code: 401, userInfo: [NSLocalizedDescriptionKey: "Key không hợp lệ hoặc không có model Gemini khả dụng."]))
        }

        let modelsEndpoint: String
        switch provider {
        case .openai: modelsEndpoint = "https://api.openai.com/v1/models"
        case .groq: modelsEndpoint = "https://api.groq.com/openai/v1/models"
        case .deepseek: modelsEndpoint = "https://api.deepseek.com/models"
        case .grok: modelsEndpoint = "https://api.x.ai/v1/models"
        case .openrouter: modelsEndpoint = "https://openrouter.ai/api/v1/models"
        case .claude: modelsEndpoint = "https://api.anthropic.com/v1/models"
        case .custom:
            let cleanBase = customEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            let stripped = cleanBase.replacingOccurrences(of: "/chat/completions", with: "")
            modelsEndpoint = stripped.hasSuffix("/") ? "\(stripped)models" : "\(stripped)/models"
        case .gemini:
            modelsEndpoint = ""
        }

        guard let url = URL(string: modelsEndpoint) else {
            throw NSError(domain: "AIClient", code: 400, userInfo: [NSLocalizedDescriptionKey: "Endpoint quét model không hợp lệ."])
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        if provider == .claude {
            req.setValue(cleanKey, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else {
            req.setValue("Bearer \(cleanKey)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await scanSession.data(for: req)
        try validateDataHTTP(response: response, data: data)

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["data"] as? [[String: Any]] else {
            throw NSError(domain: "AIClient", code: 500, userInfo: [NSLocalizedDescriptionKey: "Dữ liệu danh sách model trả về không đúng định dạng."])
        }

        let rawIDs = list.compactMap { $0["id"] as? String }
        let filtered = filterChatModels(rawIDs, provider: provider)
        guard !filtered.isEmpty else {
            throw NSError(domain: "AIClient", code: 404, userInfo: [NSLocalizedDescriptionKey: "API Key hợp lệ nhưng không có model chat nào khả dụng."])
        }

        let picked = pickFastAndDeep(from: filtered, provider: provider)
        return ModelScanResult(
            models: filtered,
            recommendedFast: picked.fast,
            recommendedDeep: picked.deep,
            endpointNote: nil
        )
    }

    private static func filterChatModels(_ raw: [String], provider: AIProvider) -> [String] {
        let excludedKeywords = [
            "embedding", "embed", "whisper", "tts", "dall-e", "imagen", "veo",
            "moderation", "audio", "realtime", "transcribe", "sora", "babbage",
            "davinci", "aqa", "lyria", "playai", "guard", "vision-preview-only",
            "speech", "image-gen", "video"
        ]

        var seen: Set<String> = []
        let filtered = raw.filter { id in
            let lower = id.lowercased()
            guard !seen.contains(id) else { return false }
            if excludedKeywords.contains(where: { lower.contains($0) }) { return false }
            switch provider {
            case .openai:
                let allowedPrefixes = ["gpt-", "o1", "o3", "o4", "chatgpt-"]
                guard allowedPrefixes.contains(where: { lower.hasPrefix($0) }) else { return false }
            case .gemini:
                guard lower.contains("gemini") || lower.contains("gemma") else { return false }
            case .claude:
                guard lower.contains("claude") else { return false }
            case .grok:
                guard lower.contains("grok") else { return false }
            case .deepseek:
                guard lower.contains("deepseek") else { return false }
            case .groq, .openrouter, .custom:
                break
            }
            seen.insert(id)
            return true
        }

        return filtered.sorted { a, b in
            let sa = modelRecencyScore(a)
            let sb = modelRecencyScore(b)
            if sa != sb { return sa > sb }
            return a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    private static func pickFastAndDeep(from models: [String], provider: AIProvider) -> (fast: String, deep: String) {
        let fastScore: (String) -> Int = { name in
            let l = name.lowercased()
            var score = modelRecencyScore(name)
            if l.contains("flash-lite") || l.contains("nano") { score += 55 }
            if l.contains("flash") || l.contains("mini") || l.contains("haiku") || l.contains("instant") { score += 80 }
            if l.contains("8b") || l.contains("chat") { score += 35 }
            if provider == .openrouter && l.contains(":free") { score += 90 }
            if l.contains("pro") || l.contains("opus") || l.contains("reasoner") || l.contains("r1") { score -= 25 }
            return score
        }

        let deepScore: (String) -> Int = { name in
            let l = name.lowercased()
            var score = modelRecencyScore(name)
            if l.contains("opus") || l.contains("reasoner") || l.contains("r1") || l.contains("o3") || l.contains("o4") { score += 85 }
            if l.contains("pro") || l.contains("sonnet") || l.contains("gpt-5") || l.contains("gpt-4.1") || l.contains("120b") || l.contains("70b") { score += 75 }
            if l.contains("grok-4") || l.contains("grok-3") { score += 65 }
            if provider == .openrouter && l.contains(":free") { score += 60 }
            if l.contains("mini") || l.contains("nano") || l.contains("lite") || l.contains("haiku") || l.contains("8b") { score -= 30 }
            return score
        }

        let bestFast = models.max(by: { fastScore($0) < fastScore($1) }) ?? models[0]
        let bestDeep = models.max(by: { deepScore($0) < deepScore($1) }) ?? bestFast
        return (bestFast, bestDeep)
    }

    private static func modelRecencyScore(_ id: String) -> Int {
        let lower = id.lowercased()
        var score = 0
        if lower.contains("preview") || lower.contains("exp") { score -= 5 }
        if lower.contains("latest") { score += 12 }
        let tokens = lower.components(separatedBy: CharacterSet(charactersIn: "-_/ :"))
        for token in tokens {
            if let num = Double(token), num > 0 && num < 100 {
                score += Int(num * 10)
            } else if token.hasPrefix("v"), let num = Double(token.dropFirst()), num > 0 && num < 100 {
                score += Int(num * 10)
            }
        }
        return score
    }

    private static func validateStreamHTTP(response: URLResponse, bytes: URLSession.AsyncBytes) async throws {
        guard let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) else { return }
        var errText = ""
        for try await line in bytes.lines {
            errText += line
            if errText.count > 460 { break }
        }
        throw NSError(
            domain: "AIClient",
            code: http.statusCode,
            userInfo: [NSLocalizedDescriptionKey: formatHTTPError(code: http.statusCode, rawBody: errText)]
        )
    }

    private static func validateDataHTTP(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) else { return }
        let errText = String(data: data, encoding: .utf8) ?? ""
        throw NSError(
            domain: "AIClient",
            code: http.statusCode,
            userInfo: [NSLocalizedDescriptionKey: formatHTTPError(code: http.statusCode, rawBody: String(errText.prefix(460)))]
        )
    }

    private static func formatHTTPError(code: Int, rawBody: String) -> String {
        switch code {
        case 401: return "API Key không hợp lệ hoặc đã bị thu hồi (401)."
        case 403: return "API Key không có quyền truy cập model/endpoint này (403). \(rawBody)"
        case 404: return "Model không tồn tại hoặc key không hỗ trợ model này (404). Hãy bấm Quét lại model."
        case 429: return "Vượt giới hạn tốc độ / hết hạn mức (429). Đã tự thử lại nhưng máy chủ vẫn bận."
        case 500...599: return "Máy chủ AI đang quá tải (\(code)). Đã tự thử lại không thành công, hãy bấm Thử lại sau vài giây."
        default: return "Lỗi API (\(code)): \(rawBody)"
        }
    }

    private static func enrichError(_ error: Error) -> Error {
        let ns = error as NSError
        let msg = ns.localizedDescription
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut:
                return NSError(domain: "AIClient", code: ns.code, userInfo: [NSLocalizedDescriptionKey: "Quá thời gian phản hồi sau khi đã thử lại. Hãy kiểm tra mạng hoặc bấm Thử lại."])
            case NSURLErrorNotConnectedToInternet:
                return NSError(domain: "AIClient", code: ns.code, userInfo: [NSLocalizedDescriptionKey: "Thiết bị đang ngoại tuyến. Hãy kiểm tra Wi-Fi hoặc 5G rồi bấm Thử lại."])
            case NSURLErrorNetworkConnectionLost:
                return NSError(domain: "AIClient", code: ns.code, userInfo: [NSLocalizedDescriptionKey: "Kết nối mạng bị ngắt giữa chừng. Hãy bấm Thử lại."])
            default: break
            }
        }
        if ns.code == 403 && (msg.contains("aiplatform.googleapis.com") || msg.contains("PERMISSION_DENIED")) {
            return NSError(domain: "AIClient", code: 403, userInfo: [NSLocalizedDescriptionKey: "Dự án Google Cloud chưa bật Vertex AI API (aiplatform.googleapis.com). Hãy đổi Cổng Gemini sang AI Studio hoặc bật Vertex AI trong Google Cloud Console."])
        }
        return error
    }
}

// MARK: - AI Patch Parser & Executor
enum AIPatchEngine {
    static func extractPatch(from text: String) -> (cleanText: String, patch: AIPatchEnvelope?) {
        let markers = ["```ipa_patch", "```json"]
        for marker in markers {
            guard let startRange = text.range(of: marker) else { continue }
            let afterStart = startRange.upperBound
            guard let endRange = text.range(of: "```", range: afterStart..<text.endIndex) else { continue }
            let rawJSON = String(text[afterStart..<endRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let data = rawJSON.data(using: .utf8),
               let decoded = try? JSONDecoder().decode(AIPatchEnvelope.self, from: data),
               !decoded.actions.isEmpty {
                var stripped = text
                stripped.removeSubrange(startRange.lowerBound..<endRange.upperBound)
                return (stripped.trimmingCharacters(in: .whitespacesAndNewlines), decoded)
            }
        }
        return (text, nil)
    }

    static func resolveSafeURL(_ relPath: String, appBundleURL: URL, workspaceRoot: URL) -> URL? {
        let clean = relPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !clean.isEmpty, !clean.contains("..") else { return nil }
        let candidate = clean.hasPrefix("Payload/")
            ? workspaceRoot.appendingPathComponent(clean)
            : appBundleURL.appendingPathComponent(clean)
        guard candidate.standardizedFileURL.path.hasPrefix(workspaceRoot.standardizedFileURL.path) else { return nil }
        return candidate
    }

    static func targetURLs(for actions: [AIPatchAction], appBundleURL: URL, workspaceRoot: URL) -> [URL] {
        var urls: [URL] = []
        let infoURL = appBundleURL.appendingPathComponent("Info.plist")
        for action in actions {
            switch action.type {
            case "set_plist", "delete_plist":
                if !urls.contains(infoURL) { urls.append(infoURL) }
            case "patch_plist_file", "delete_path", "write_text_file", "replace_in_file":
                if let p = action.path,
                   let u = resolveSafeURL(p, appBundleURL: appBundleURL, workspaceRoot: workspaceRoot),
                   !urls.contains(u) {
                    urls.append(u)
                }
            default: break
            }
        }
        return urls
    }

    static func apply(actions: [AIPatchAction], appBundleURL: URL, workspaceRoot: URL) -> [String] {
        var logs: [String] = []
        let infoURL = appBundleURL.appendingPathComponent("Info.plist")
        let fm = FileManager.default

        func convertValue(_ raw: String, type: String?) -> Any {
            switch (type ?? "string").lowercased() {
            case "bool", "boolean":
                return ["true", "1", "yes"].contains(raw.lowercased())
            case "int", "integer", "number":
                return Int(raw) ?? 0
            case "array_int":
                return raw.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            case "array", "array_string":
                return raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            default:
                return raw
            }
        }

        for action in actions {
            switch action.type {
            case "set_plist":
                guard let key = action.key, let val = action.value, var dict = PlistHelper.readDict(url: infoURL) else {
                    logs.append("⚠️ Bỏ qua set_plist (thiếu key/value)")
                    continue
                }
                dict[key] = convertValue(val, type: action.valueType)
                do {
                    try PlistHelper.writeDict(dict, to: infoURL)
                    logs.append("✓ Sửa Info.plist: \(key) = \(val)")
                } catch {
                    logs.append("❌ Lỗi ghi Info.plist: \(error.localizedDescription)")
                }

            case "delete_plist":
                guard let key = action.key, var dict = PlistHelper.readDict(url: infoURL) else { continue }
                dict.removeValue(forKey: key)
                do {
                    try PlistHelper.writeDict(dict, to: infoURL)
                    logs.append("✓ Đã xóa key Info.plist: \(key)")
                } catch {
                    logs.append("❌ Lỗi xóa key \(key): \(error.localizedDescription)")
                }

            case "patch_plist_file":
                guard let rel = action.path,
                      let target = resolveSafeURL(rel, appBundleURL: appBundleURL, workspaceRoot: workspaceRoot),
                      let key = action.key,
                      var dict = PlistHelper.readDict(url: target) else {
                    logs.append("⚠️ Không đọc được Plist: \(action.path ?? "")")
                    continue
                }
                if let val = action.value {
                    dict[key] = convertValue(val, type: action.valueType)
                } else {
                    dict.removeValue(forKey: key)
                }
                do {
                    try PlistHelper.writeDict(dict, to: target)
                    logs.append("✓ Sửa \(rel): \(key)")
                } catch {
                    logs.append("❌ Lỗi lưu \(rel): \(error.localizedDescription)")
                }

            case "delete_path":
                guard let rel = action.path,
                      let target = resolveSafeURL(rel, appBundleURL: appBundleURL, workspaceRoot: workspaceRoot) else {
                    logs.append("⚠️ Đường dẫn không hợp lệ: \(action.path ?? "")")
                    continue
                }
                if fm.fileExists(atPath: target.path) {
                    do {
                        try fm.removeItem(at: target)
                        logs.append("✓ Đã xóa: \(rel)")
                    } catch {
                        logs.append("❌ Lỗi xóa \(rel): \(error.localizedDescription)")
                    }
                } else {
                    logs.append("• Không tồn tại: \(rel)")
                }

            case "write_text_file":
                guard let rel = action.path,
                      let target = resolveSafeURL(rel, appBundleURL: appBundleURL, workspaceRoot: workspaceRoot),
                      let content = action.content else {
                    logs.append("⚠️ Thiếu nội dung cho write_text_file")
                    continue
                }
                do {
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data(content.utf8).write(to: target, options: .atomic)
                    logs.append("✓ Đã ghi tệp: \(rel)")
                } catch {
                    logs.append("❌ Lỗi ghi \(rel): \(error.localizedDescription)")
                }

            case "replace_in_file":
                guard let rel = action.path,
                      let target = resolveSafeURL(rel, appBundleURL: appBundleURL, workspaceRoot: workspaceRoot),
                      let find = action.find,
                      let replace = action.replace,
                      let text = try? String(contentsOf: target, encoding: .utf8) else {
                    logs.append("⚠️ Không đọc được tệp để thay chuỗi: \(action.path ?? "")")
                    continue
                }
                let updated = text.replacingOccurrences(of: find, with: replace)
                do {
                    try Data(updated.utf8).write(to: target, options: .atomic)
                    logs.append("✓ Đã thay chuỗi trong \(rel)")
                } catch {
                    logs.append("❌ Lỗi ghi \(rel): \(error.localizedDescription)")
                }

            default:
                logs.append("⚠️ Không hỗ trợ lệnh: \(action.type)")
            }
        }
        return logs
    }
}

// MARK: - Native UIKit File Picker & Share Helper (Hỗ trợ đầy đủ .p12 & .mobileprovision)
@MainActor
final class NativeFilePicker: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    static let shared = NativeFilePicker()

    private var completion: (([URL]) -> Void)?
    private weak var activePicker: UIDocumentPickerViewController?
    private var queuedAllowsMultiple = false
    private var queuedTypes: [UTType]?
    private var isPresentationPending = false

    static var supportedTypes: [UTType] {
        var list: [UTType] = [.item, .data, .content, .archive, .zip, .json, .propertyList, .plainText, .image, .png, .jpeg, .pkcs12]
        for ext in ["ipa", "dylib", "deb", "plist", "mobileprovision", "p12", "pfx", "strings", "xml", "cfg", "lua"] {
            if let t = UTType(filenameExtension: ext) { list.append(t) }
        }
        return list
    }

    static var p12Types: [UTType] {
        var list: [UTType] = [.pkcs12, .data, .item]
        if let p12 = UTType(filenameExtension: "p12") { list.insert(p12, at: 0) }
        if let pfx = UTType(filenameExtension: "pfx") { list.insert(pfx, at: 1) }
        return list
    }

    static var mobileProvisionTypes: [UTType] {
        var list: [UTType] = [.data, .item]
        if let mp = UTType(filenameExtension: "mobileprovision") { list.insert(mp, at: 0) }
        return list
    }

    static func dismissKeyboard() {
        _ = UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private var isPickerOnScreen: Bool {
        guard let picker = activePicker else { return false }
        return picker.presentingViewController != nil || picker.isBeingPresented
    }

    func pick(allowsMultiple: Bool = false, types: [UTType]? = nil, completion: @escaping ([URL]) -> Void) {
        Self.dismissKeyboard()
        guard !isPickerOnScreen, !isPresentationPending else { return }

        self.completion = completion
        queuedAllowsMultiple = allowsMultiple
        queuedTypes = types
        isPresentationPending = true
        attemptPresent(retriesLeft: 8)
    }

    private func attemptPresent(retriesLeft: Int) {
        guard let presenter = Self.topViewController() else {
            let handler = completion
            completion = nil
            isPresentationPending = false
            handler?([])
            return
        }

        if Self.isTransitioning(presenter) {
            guard retriesLeft > 0 else {
                completion = nil
                isPresentationPending = false
                return
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                self?.attemptPresent(retriesLeft: retriesLeft - 1)
            }
            return
        }

        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: queuedTypes ?? Self.supportedTypes,
            asCopy: true
        )
        picker.delegate = self
        picker.allowsMultipleSelection = queuedAllowsMultiple
        picker.shouldShowFileExtensions = true
        picker.modalPresentationStyle = .formSheet
        picker.presentationController?.delegate = self

        activePicker = picker
        isPresentationPending = false
        presenter.present(picker, animated: true)
    }

    private static func isTransitioning(_ vc: UIViewController) -> Bool {
        vc.isBeingPresented || vc.isBeingDismissed || vc.isMovingToParent || vc.isMovingFromParent || vc is UIAlertController
    }

    nonisolated func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        Task { @MainActor in
            let handler = self.completion
            self.completion = nil
            self.isPresentationPending = false
            handler?(urls)
        }
    }

    nonisolated func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        Task { @MainActor in
            self.completion = nil
            self.isPresentationPending = false
        }
    }

    nonisolated func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        Task { @MainActor in
            self.completion = nil
            self.isPresentationPending = false
        }
    }

    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        let window = activeScene?.windows.first(where: { $0.isKeyWindow }) ?? activeScene?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}

@MainActor
enum NativeShareHelper {
    static func share(url: URL) {
        guard let presenter = NativeFilePicker.topViewController() else { return }
        let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let pop = vc.popoverPresentationController {
            pop.sourceView = presenter.view
            pop.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
            pop.permittedArrowDirections = []
        }
        presenter.present(vc, animated: true)
    }
}
// === HẾT PHẦN 2/5 ===
// ============================================================================
// TUEEHUB IPA STUDIO v7.1 — PHẦN 3/5
// Dán nối tiếp ngay sau dòng "// === HẾT PHẦN 2/5 ==="
// ============================================================================

// MARK: - Workspace Value Models, Exported IPAs & Multi-Level Undo (v7.1)
struct IPAFileNode: Identifiable, Hashable, Sendable {
    var id: String { url.path }
    let url: URL
    let name: String
    let relativePath: String
    let isDirectory: Bool
    let sizeBytes: Int64

    var formattedSize: String {
        isDirectory ? "Thư mục" : ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }

    var isTextEditable: Bool {
        let ext = url.pathExtension.lowercased()
        return ["plist", "json", "txt", "xml", "strings", "entitlements", "cfg", "ini", "lua", "luau", "js", "html", "css", "md", "yaml", "yml", "swift"].contains(ext)
    }

    var isImageFile: Bool {
        let ext = url.pathExtension.lowercased()
        return ["png", "jpg", "jpeg", "webp", "gif"].contains(ext)
    }

    var iconName: String {
        if isDirectory { return "folder.fill" }
        if isImageFile { return "photo.fill" }
        if isTextEditable { return "doc.text.fill" }
        let ext = url.pathExtension.lowercased()
        if ext == "dylib" || ext == "framework" { return "puzzlepiece.extension.fill" }
        return "doc.fill"
    }

    var iconColor: Color {
        if isDirectory { return Color.accentColor }
        if isImageFile { return Color.orange }
        if isTextEditable { return Color.green }
        let ext = url.pathExtension.lowercased()
        if ext == "dylib" || ext == "framework" { return Color.purple }
        return Color.secondary
    }
}

struct ExportedIPAItem: Identifiable, Hashable, Sendable {
    var id: String { url.path }
    let url: URL
    let fileName: String
    let sizeBytes: Int64
    let createdAt: Date

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

struct SideloadCheckItem: Identifiable, Sendable {
    let id: String
    let title: String
    let detail: String
    let passed: Bool
    let isCritical: Bool
}

struct IPAWorkspaceSummary: Sendable {
    let sourceFileName: String
    let originalIPASize: Int64
    let workspaceRoot: URL
    let appBundleURL: URL
    let infoPlistURL: URL
    let displayName: String
    let bundleID: String
    let version: String
    let buildNumber: String
    let minOS: String
    let executableName: String
    let fileSharingEnabled: Bool
    let hasSupportedDevicesLimit: Bool
    let hasPlugIns: Bool
    let hasWatchDir: Bool
    let hasCodeSignature: Bool
    let urlSchemes: [String]
    let urlSchemeCount: Int
    let removableLprojCount: Int
    let pluginNames: [String]
    let frameworkNames: [String]
    let totalFilesCount: Int
    let provisionSummary: String?
    let machO: MachOInfo?
    let sha256Short: String
    let iconPath: URL?
    let iconPNGData: Data?

    var sideloadChecklist: [SideloadCheckItem] {
        var items: [SideloadCheckItem] = []
        let decrypted = machO?.isEncrypted != true
        items.append(SideloadCheckItem(
            id: "fairplay",
            title: decrypted ? "Binary đã giải mã" : "Binary còn mã hóa FairPlay",
            detail: decrypted ? "Sẵn sàng inject dylib & ký lại." : "App cài bằng tài khoản khác sẽ crash khi mở.",
            passed: decrypted,
            isCritical: true
        ))
        items.append(SideloadCheckItem(
            id: "plugins",
            title: hasPlugIns ? "Còn \(pluginNames.count) PlugIns" : "Đã sạch PlugIns",
            detail: hasPlugIns ? "Tài khoản Free Apple ID thường báo lỗi khi ký Extension." : "Không vướng giới hạn App ID phụ.",
            passed: !hasPlugIns,
            isCritical: false
        ))
        items.append(SideloadCheckItem(
            id: "devices",
            title: hasSupportedDevicesLimit ? "Có giới hạn UISupportedDevices" : "Không giới hạn thiết bị",
            detail: hasSupportedDevicesLimit ? "Nên gỡ để cài được lên mọi iPhone/iPad." : "Tương thích rộng.",
            passed: !hasSupportedDevicesLimit,
            isCritical: false
        ))
        items.append(SideloadCheckItem(
            id: "filesharing",
            title: fileSharingEnabled ? "Đã bật Chia sẻ Tệp" : "Chưa bật Chia sẻ Tệp",
            detail: fileSharingEnabled ? "Truy cập thư mục Documents từ app Tệp." : "Bật để dễ chép dữ liệu / mod game.",
            passed: fileSharingEnabled,
            isCritical: false
        ))
        return items
    }
}

struct UndoSnapshotEntry: Sendable {
    let targetURL: URL
    let backupURL: URL?
    let existedBefore: Bool
}

struct UndoStep: Identifiable, Sendable {
    let id: UUID
    let label: String
    let stepFolder: URL
    let entries: [UndoSnapshotEntry]
}

struct ToastBannerData: Equatable, Sendable {
    let id = UUID()
    let text: String
    let isError: Bool
}

// MARK: - Persistent Multi-Session Chat Models
struct PersistedAttachmentMeta: Codable, Sendable {
    let id: UUID
    let fileName: String
    let fileExtension: String
    let localPath: String
    let fileSizeBytes: Int64
    let kind: AttachmentKind
    let extractedText: String?
    let summaryNote: String
}

struct PersistedMessage: Codable, Sendable {
    let id: UUID
    let isUser: Bool
    let text: String
    let modelBadge: String?
    let patch: AIPatchEnvelope?
    let patchApplied: Bool
    let createdAt: Date
    let attachments: [PersistedAttachmentMeta]
}

struct PersistedChatSession: Codable, Identifiable, Sendable {
    let id: UUID
    var title: String
    var updatedAt: Date
    var messages: [PersistedMessage]
}

struct ChatSessionSummary: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let updatedAt: Date
    let messageCount: Int
    let preview: String
}

enum ChatHistoryStorage {
    private static var sessionsDir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("AIChatSessions_v65", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func fileURL(for id: UUID) -> URL {
        sessionsDir.appendingPathComponent("\(id.uuidString).json")
    }

    static func save(_ session: PersistedChatSession) {
        let url = fileURL(for: session.id)
        Task.detached(priority: .utility) {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(session) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    static func loadAllSummaries() -> [ChatSessionSummary] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: sessionsDir, includingPropertiesForKeys: nil) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var list: [ChatSessionSummary] = []

        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let session = try? decoder.decode(PersistedChatSession.self, from: data) else { continue }
            let preview = session.messages.last?.text
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            list.append(ChatSessionSummary(
                id: session.id,
                title: session.title,
                updatedAt: session.updatedAt,
                messageCount: session.messages.count,
                preview: String(preview.prefix(80))
            ))
        }
        return list.sorted { $0.updatedAt > $1.updatedAt }
    }

    static func loadSession(id: UUID) -> PersistedChatSession? {
        let url = fileURL(for: id)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(PersistedChatSession.self, from: data)
    }

    static func deleteSession(id: UUID) {
        try? FileManager.default.removeItem(at: fileURL(for: id))
    }

    static func deleteAllSessions() {
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: sessionsDir, includingPropertiesForKeys: nil) {
            for f in files { try? fm.removeItem(at: f) }
        }
    }
}

// MARK: - Observable Message Model
@Observable
@MainActor
final class AIMessage: Identifiable {
    let id: UUID
    let isUser: Bool
    var text: String
    var modelBadge: String?
    var statusNote: String?
    var patch: AIPatchEnvelope?
    var patchApplied: Bool
    var isStreaming: Bool
    var waitingSeconds: Int
    var failedPrompt: String?
    var failedAttachments: [ChatAttachment]
    let attachments: [ChatAttachment]
    let createdAt: Date

    init(
        id: UUID = UUID(),
        isUser: Bool,
        text: String,
        modelBadge: String? = nil,
        statusNote: String? = nil,
        patch: AIPatchEnvelope? = nil,
        patchApplied: Bool = false,
        isStreaming: Bool = false,
        waitingSeconds: Int = 0,
        failedPrompt: String? = nil,
        failedAttachments: [ChatAttachment] = [],
        attachments: [ChatAttachment] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.isUser = isUser
        self.text = text
        self.modelBadge = modelBadge
        self.statusNote = statusNote
        self.patch = patch
        self.patchApplied = patchApplied
        self.isStreaming = isStreaming
        self.waitingSeconds = waitingSeconds
        self.failedPrompt = failedPrompt
        self.failedAttachments = failedAttachments
        self.attachments = attachments
        self.createdAt = createdAt
    }

    func toPersisted() -> PersistedMessage {
        let metas = attachments.map { att in
            PersistedAttachmentMeta(
                id: att.id,
                fileName: att.fileName,
                fileExtension: att.fileExtension,
                localPath: att.localURL.path,
                fileSizeBytes: att.fileSizeBytes,
                kind: att.kind,
                extractedText: att.extractedText,
                summaryNote: att.summaryNote
            )
        }
        return PersistedMessage(
            id: id,
            isUser: isUser,
            text: text,
            modelBadge: modelBadge,
            patch: patch,
            patchApplied: patchApplied,
            createdAt: createdAt,
            attachments: metas
        )
    }

    static func fromPersisted(_ p: PersistedMessage) -> AIMessage {
        let restoredAttachments: [ChatAttachment] = p.attachments.map { meta in
            let url = URL(fileURLWithPath: meta.localPath)
            var imgData: Data?
            var thumbData: Data?
            if meta.kind == .image, FileManager.default.fileExists(atPath: url.path),
               let raw = try? Data(contentsOf: url) {
                imgData = raw
                thumbData = raw
            }
            return ChatAttachment(
                id: meta.id,
                fileName: meta.fileName,
                fileExtension: meta.fileExtension,
                localURL: url,
                fileSizeBytes: meta.fileSizeBytes,
                kind: meta.kind,
                extractedText: meta.extractedText,
                imageJPEGData: imgData,
                imageThumbnailData: thumbData,
                summaryNote: meta.summaryNote
            )
        }
        return AIMessage(
            id: p.id,
            isUser: p.isUser,
            text: p.text,
            modelBadge: p.modelBadge,
            patch: p.patch,
            patchApplied: p.patchApplied,
            attachments: restoredAttachments,
            createdAt: p.createdAt
        )
    }
}

// MARK: - Key Scan Validation State
enum KeyValidationState: Equatable, Sendable {
    case empty
    case scanning
    case valid(count: Int, note: String?)
    case invalid(String)
}

// MARK: - Store 0 (v7.1): Certificate Vault & Direct Install Gate Controller
@Observable
@MainActor
final class CertificateStore {
    var certificates: [CertificateProfile] = []
    var activeCertificateID: UUID?
    var embedProvisionOnExport: Bool = true
    var syncFixedBundleIDOnExport: Bool = false
    // Nếu có server ký cố định, dán sẵn URL vào đây (vd: "https://sign.domaincuaban.com/api/sign")
    static let defaultSigningServerURL = ""

    var installMethod: DirectInstallMethod = .directInstall
    var signingServerURL: String = CertificateStore.defaultSigningServerURL

    var showCertificateGateSheet: Bool = false
    var gateReasonText: String? = nil
    var isValidatingImport: Bool = false
    var importErrorMessage: String? = nil

    @ObservationIgnored private var pendingInstallAction: ((CertificateProfile) -> Void)?
    @ObservationIgnored var onNotifyToast: ((String, Bool) -> Void)?

    private let activeCertKey = "IPAStudio_v7_ActiveCertID"
    private let embedProvKey = "IPAStudio_v7_EmbedProv"
    private let syncBundleKey = "IPAStudio_v7_SyncBundleID"
    private let installMethodKey = "IPAStudio_v72_InstallMethod"
    private let signingServerKey = "IPAStudio_v71_SigningServerURL"

    init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: embedProvKey) != nil {
            embedProvisionOnExport = defaults.bool(forKey: embedProvKey)
        }
        if defaults.object(forKey: syncBundleKey) != nil {
            syncFixedBundleIDOnExport = defaults.bool(forKey: syncBundleKey)
        }
        if let rawMethod = defaults.string(forKey: installMethodKey),
           let parsed = DirectInstallMethod(rawValue: rawMethod) {
            installMethod = parsed
        }
        let savedServer = defaults.string(forKey: signingServerKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        signingServerURL = savedServer.isEmpty ? Self.defaultSigningServerURL : savedServer

        if let rawID = defaults.string(forKey: activeCertKey), let parsed = UUID(uuidString: rawID) {
            activeCertificateID = parsed
        }
        reloadCertificates()
    }

    var activeCertificate: CertificateProfile? {
        if let id = activeCertificateID, let match = certificates.first(where: { $0.id == id }) {
            return match
        }
        return certificates.first(where: { !$0.isExpired }) ?? certificates.first
    }

    var hasUsableCertificate: Bool {
        guard let cert = activeCertificate else { return false }
        return !cert.isExpired
            && CertificateValidator.filesExist(for: cert)
            && KeychainStore.read(account: cert.keychainPasswordAccount) != nil
    }

    var hasValidSigningServer: Bool {
        let trimmed = signingServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme?.lowercased() == "https", url.host != nil else {
            return false
        }
        return true
    }

    var requiresSigningServer: Bool {
        installMethod == .otaSigningServer
    }

    var isReadyForDirectInstall: Bool {
        guard hasUsableCertificate else { return false }
        if requiresSigningServer {
            return hasValidSigningServer
        }
        return true
    }

    var hasPendingInstallAction: Bool {
        pendingInstallAction != nil
    }

    func setEmbedProvisionOnExport(_ value: Bool) {
        embedProvisionOnExport = value
        UserDefaults.standard.set(value, forKey: embedProvKey)
    }

    func setSyncFixedBundleIDOnExport(_ value: Bool) {
        syncFixedBundleIDOnExport = value
        UserDefaults.standard.set(value, forKey: syncBundleKey)
    }

    func setInstallMethod(_ method: DirectInstallMethod) {
        installMethod = method
        UserDefaults.standard.set(method.rawValue, forKey: installMethodKey)
        Haptics.selection()
    }

    func setSigningServerURL(_ value: String) {
        signingServerURL = value
        UserDefaults.standard.set(value, forKey: signingServerKey)
    }

    func reloadCertificates() {
        let loaded = CertificateValidator.loadAllProfiles()
        certificates = loaded.sorted { $0.importedAt > $1.importedAt }
        if let activeID = activeCertificateID, !certificates.contains(where: { $0.id == activeID }) {
            activeCertificateID = certificates.first(where: { !$0.isExpired })?.id ?? certificates.first?.id
            persistActiveSelection()
        } else if activeCertificateID == nil, let first = certificates.first(where: { !$0.isExpired }) ?? certificates.first {
            activeCertificateID = first.id
            persistActiveSelection()
        }
    }

    func selectCertificate(_ id: UUID) {
        activeCertificateID = id
        persistActiveSelection()
        Haptics.selection()
    }

    func deleteCertificate(_ cert: CertificateProfile) {
        CertificateValidator.removeStoredFiles(for: cert)
        certificates.removeAll { $0.id == cert.id }
        CertificateValidator.saveAllProfiles(certificates)
        if activeCertificateID == cert.id {
            activeCertificateID = certificates.first(where: { !$0.isExpired })?.id ?? certificates.first?.id
            persistActiveSelection()
        }
        Haptics.light()
        onNotifyToast?("Đã xóa chứng chỉ \(cert.displayName)", false)
    }

    func openCertificateManager() {
        pendingInstallAction = nil
        gateReasonText = nil
        importErrorMessage = nil
        showCertificateGateSheet = true
    }

    /// Yêu cầu xác thực chứng chỉ .p12 + .mobileprovision + mật khẩu trước khi cài thẳng ứng dụng về máy
    func requireCertificateAndExecute(
        reason: String = "Bắt buộc nhập chứng chỉ .p12, tệp .mobileprovision và mật khẩu hợp lệ để ký và cài thẳng ứng dụng về máy.",
        action: @escaping (CertificateProfile) -> Void
    ) {
        if isReadyForDirectInstall, let cert = activeCertificate {
            action(cert)
            return
        }
        pendingInstallAction = action
        if !hasUsableCertificate {
            if let current = activeCertificate, current.isExpired {
                gateReasonText = "Chứng chỉ \"\(current.displayName)\" đã hết hạn. Hãy nhập bộ .p12 & .mobileprovision mới để ký cài đặt."
            } else {
                gateReasonText = reason
            }
        } else if requiresSigningServer && !hasValidSigningServer {
            gateReasonText = "Đã có chứng chỉ hợp lệ. Hãy nhập URL Server ký (https://...) để tiến hành ký .ipa và cài thẳng về iPhone."
        } else {
            gateReasonText = reason
        }
        importErrorMessage = nil
        Haptics.medium()
        showCertificateGateSheet = true
    }

    func confirmExistingCertificateAndProceed() {
        guard hasUsableCertificate, let cert = activeCertificate else {
            importErrorMessage = "Chứng chỉ hiện tại không hợp lệ hoặc đã hết hạn."
            Haptics.error()
            return
        }
        if requiresSigningServer && !hasValidSigningServer {
            importErrorMessage = "Vui lòng nhập URL Server ký chuẩn https:// để ký ứng dụng trước khi cài."
            Haptics.error()
            return
        }
        let action = pendingInstallAction
        pendingInstallAction = nil
        gateReasonText = nil
        showCertificateGateSheet = false
        Haptics.success()
        action?(cert)
    }

    func cancelGate() {
        pendingInstallAction = nil
        gateReasonText = nil
        importErrorMessage = nil
        showCertificateGateSheet = false
    }

    func importAndVerify(
        p12URL: URL?,
        provisionURL: URL?,
        password: String,
        customName: String
    ) {
        guard let p12URL else {
            importErrorMessage = CertificateError.missingP12.localizedDescription
            Haptics.error()
            return
        }
        guard let provisionURL else {
            importErrorMessage = CertificateError.missingProvision.localizedDescription
            Haptics.error()
            return
        }
        guard !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            importErrorMessage = CertificateError.emptyPassword.localizedDescription
            Haptics.error()
            return
        }

        isValidatingImport = true
        importErrorMessage = nil

        Task {
            do {
                let profile = try await Task.detached(priority: .userInitiated) {
                    try CertificateValidator.importAndValidate(
                        p12URL: p12URL,
                        provisionURL: provisionURL,
                        password: password,
                        customDisplayName: customName
                    )
                }.value

                isValidatingImport = false
                certificates.insert(profile, at: 0)
                CertificateValidator.saveAllProfiles(certificates)
                activeCertificateID = profile.id
                persistActiveSelection()
                Haptics.success()

                if profile.isExpired {
                    importErrorMessage = "Đã lưu chứng chỉ nhưng tệp .mobileprovision này đã hết hạn. Vui lòng chọn bộ chứng chỉ còn hạn."
                    return
                }

                onNotifyToast?("Xác thực chứng chỉ thành công: \(profile.displayName)", false)

                if let action = pendingInstallAction {
                    if requiresSigningServer && !hasValidSigningServer {
                        importErrorMessage = "Đã lưu chứng chỉ! Hãy dán URL Server ký (https://...) ở mục bên trên rồi bấm Cài về máy ngay."
                        return
                    }
                    pendingInstallAction = nil
                    gateReasonText = nil
                    showCertificateGateSheet = false
                    try? await Task.sleep(for: .milliseconds(260))
                    action(profile)
                }
            } catch {
                isValidatingImport = false
                importErrorMessage = error.localizedDescription
                Haptics.error()
            }
        }
    }

    private func persistActiveSelection() {
        if let id = activeCertificateID {
            UserDefaults.standard.set(id.uuidString, forKey: activeCertKey)
        } else {
            UserDefaults.standard.removeObject(forKey: activeCertKey)
        }
    }
}

// MARK: - Store 1: API Configuration, Keychain & Auto Model Scanner
@Observable
@MainActor
final class APIConfigStore {
    var selectedProvider: AIProvider = .gemini
    var contextDepth: AIContextDepth = .fast
    var geminiEndpointMode: GeminiEndpointMode = .auto
    var customEndpoint: String = ""
    var customSystemInstruction: String = ""
    var useStreaming: Bool = true

    private(set) var keyCache: [AIProvider: String] = [:]
    var scannedModelsByProvider: [AIProvider: [String]] = [:]
    var fastModelByProvider: [AIProvider: String] = [:]
    var deepModelByProvider: [AIProvider: String] = [:]
    var validationByProvider: [AIProvider: KeyValidationState] = [:]

    @ObservationIgnored var onCancelActiveChatRequest: (() -> Void)?
    @ObservationIgnored var onNotifyToast: ((String, Bool) -> Void)?
    @ObservationIgnored private var scanTasks: [AIProvider: Task<Void, Never>] = [:]
    @ObservationIgnored private var debounceTasks: [AIProvider: Task<Void, Never>] = [:]

    private let providerKey = "IPAStudio_v6_Provider"
    private let geminiModeKey = "IPAStudio_v6_GeminiMode"
    private let depthKey = "IPAStudio_v6_Depth"
    private let streamingKey = "IPAStudio_v6_Streaming"
    private let customEndpointKey = "IPAStudio_CustomEndpoint"
    private let customSystemKey = "IPAStudio_v65_CustomSystem"
    private let scannedModelsKey = "IPAStudio_v6_ScannedModels"
    private let fastModelsKey = "IPAStudio_v6_FastModels"
    private let deepModelsKey = "IPAStudio_v6_DeepModels"

    init() {
        KeychainStore.migrateLegacyUserDefaultsIfNeeded(providerRawValues: AIProvider.allCases.map(\.rawValue))

        let defaults = UserDefaults.standard
        if let rawP = defaults.string(forKey: providerKey), let parsed = AIProvider(rawValue: rawP) {
            selectedProvider = parsed
        }
        if let rawMode = defaults.string(forKey: geminiModeKey), let parsedMode = GeminiEndpointMode(rawValue: rawMode) {
            geminiEndpointMode = parsedMode
        }
        if let rawD = defaults.string(forKey: depthKey), let parsedD = AIContextDepth(rawValue: rawD) {
            contextDepth = parsedD
        }
        if defaults.object(forKey: streamingKey) != nil {
            useStreaming = defaults.bool(forKey: streamingKey)
        }
        customEndpoint = defaults.string(forKey: customEndpointKey) ?? ""
        customSystemInstruction = defaults.string(forKey: customSystemKey) ?? ""

        if let data = defaults.data(forKey: scannedModelsKey),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            for (k, v) in decoded {
                if let p = AIProvider(rawValue: k) { scannedModelsByProvider[p] = v }
            }
        }
        if let dict = defaults.dictionary(forKey: fastModelsKey) as? [String: String] {
            for (k, v) in dict {
                if let p = AIProvider(rawValue: k) { fastModelByProvider[p] = v }
            }
        }
        if let dict = defaults.dictionary(forKey: deepModelsKey) as? [String: String] {
            for (k, v) in dict {
                if let p = AIProvider(rawValue: k) { deepModelByProvider[p] = v }
            }
        }

        for provider in AIProvider.allCases {
            if let secret = KeychainStore.read(account: provider.rawValue), !secret.isEmpty {
                keyCache[provider] = secret
                if let cachedModels = scannedModelsByProvider[provider], !cachedModels.isEmpty {
                    validationByProvider[provider] = .valid(count: cachedModels.count, note: nil)
                }
            } else {
                validationByProvider[provider] = .empty
            }
        }
    }

    var currentAPIKey: String { keyCache[selectedProvider] ?? "" }
    var activeModel: String { model(for: selectedProvider, depth: contextDepth) }

    func apiKey(for provider: AIProvider) -> String { keyCache[provider] ?? "" }

    func hasKey(for provider: AIProvider) -> Bool {
        !(keyCache[provider] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func availableModels(for provider: AIProvider) -> [String] {
        if let scanned = scannedModelsByProvider[provider], !scanned.isEmpty {
            return scanned
        }
        return provider.presetModels
    }

    func model(for provider: AIProvider, depth: AIContextDepth) -> String {
        switch depth {
        case .fast:
            if let saved = fastModelByProvider[provider], !saved.isEmpty { return saved }
            return availableModels(for: provider).first ?? provider.presetModels.first ?? ""
        case .deep:
            if let saved = deepModelByProvider[provider], !saved.isEmpty { return saved }
            let list = availableModels(for: provider)
            return list.count > 1 ? list[1] : (list.first ?? provider.presetModels.first ?? "")
        }
    }

    func validationState(for provider: AIProvider) -> KeyValidationState {
        validationByProvider[provider] ?? (hasKey(for: provider) ? .valid(count: availableModels(for: provider).count, note: nil) : .empty)
    }

    func switchProvider(_ provider: AIProvider) {
        guard selectedProvider != provider else { return }
        onCancelActiveChatRequest?()
        selectedProvider = provider
        UserDefaults.standard.set(provider.rawValue, forKey: providerKey)
        Haptics.selection()
    }

    func switchDepth(_ depth: AIContextDepth) {
        guard contextDepth != depth else { return }
        onCancelActiveChatRequest?()
        contextDepth = depth
        UserDefaults.standard.set(depth.rawValue, forKey: depthKey)
        Haptics.selection()
    }

    func setModel(_ modelName: String, for provider: AIProvider, depth: AIContextDepth) {
        let clean = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        onCancelActiveChatRequest?()
        switch depth {
        case .fast:
            fastModelByProvider[provider] = clean
            persistModelDict(fastModelByProvider, key: fastModelsKey)
        case .deep:
            deepModelByProvider[provider] = clean
            persistModelDict(deepModelByProvider, key: deepModelsKey)
        }
        Haptics.selection()
    }

    func setGeminiEndpointMode(_ mode: GeminiEndpointMode) {
        guard geminiEndpointMode != mode else { return }
        onCancelActiveChatRequest?()
        geminiEndpointMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: geminiModeKey)
        if hasKey(for: .gemini) {
            scanModels(for: .gemini, userInitiated: false)
        }
    }

    func setCustomEndpoint(_ value: String) {
        customEndpoint = value
        UserDefaults.standard.set(value, forKey: customEndpointKey)
    }

    func setCustomSystemInstruction(_ value: String) {
        customSystemInstruction = value
        UserDefaults.standard.set(value, forKey: customSystemKey)
    }

    func setUseStreaming(_ value: Bool) {
        useStreaming = value
        UserDefaults.standard.set(value, forKey: streamingKey)
    }

    func updateAPIKey(_ newValue: String, for provider: AIProvider) {
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let previous = keyCache[provider] ?? ""
        if trimmed == previous { return }

        if trimmed.isEmpty {
            keyCache.removeValue(forKey: provider)
            KeychainStore.delete(account: provider.rawValue)
            debounceTasks[provider]?.cancel()
            scanTasks[provider]?.cancel()
            scannedModelsByProvider.removeValue(forKey: provider)
            validationByProvider[provider] = .empty
            persistScannedModels()
            return
        }

        keyCache[provider] = trimmed
        KeychainStore.save(trimmed, account: provider.rawValue)

        debounceTasks[provider]?.cancel()
        let looksLikePaste = abs(trimmed.count - previous.count) >= 10
        let delayMs: UInt64 = looksLikePaste ? 350 : 900

        debounceTasks[provider] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled else { return }
            self?.scanModels(for: provider, userInitiated: false)
        }
    }

    func scanModels(for provider: AIProvider, userInitiated: Bool) {
        let key = apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            validationByProvider[provider] = .empty
            if userInitiated {
                onNotifyToast?("Hãy dán API Key trước khi quét.", true)
            }
            return
        }

        scanTasks[provider]?.cancel()
        validationByProvider[provider] = .scanning
        let mode = geminiEndpointMode
        let customEP = customEndpoint

        scanTasks[provider] = Task { [weak self] in
            do {
                let result = try await AIClient.scanModels(
                    provider: provider,
                    apiKey: key,
                    geminiMode: mode,
                    customEndpoint: customEP
                )
                guard !Task.isCancelled, let self else { return }

                self.scannedModelsByProvider[provider] = result.models
                self.persistScannedModels()

                if let currentFast = self.fastModelByProvider[provider], result.models.contains(currentFast) {
                    // Giữ lựa chọn tay nếu còn hợp lệ
                } else {
                    self.fastModelByProvider[provider] = result.recommendedFast
                    self.persistModelDict(self.fastModelByProvider, key: self.fastModelsKey)
                }

                if let currentDeep = self.deepModelByProvider[provider], result.models.contains(currentDeep) {
                    // Giữ lựa chọn tay nếu còn hợp lệ
                } else {
                    self.deepModelByProvider[provider] = result.recommendedDeep
                    self.persistModelDict(self.deepModelByProvider, key: self.deepModelsKey)
                }

                self.validationByProvider[provider] = .valid(count: result.models.count, note: result.endpointNote)
                if userInitiated {
                    Haptics.success()
                    self.onNotifyToast?("Đã quét \(result.models.count) model khả dụng cho \(provider.rawValue)", false)
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.validationByProvider[provider] = .invalid(error.localizedDescription)
                if userInitiated {
                    Haptics.error()
                }
            }
        }
    }

    private func persistScannedModels() {
        var raw: [String: [String]] = [:]
        for (p, list) in scannedModelsByProvider { raw[p.rawValue] = list }
        if let data = try? JSONEncoder().encode(raw) {
            UserDefaults.standard.set(data, forKey: scannedModelsKey)
        }
    }

    private func persistModelDict(_ dict: [AIProvider: String], key: String) {
        var raw: [String: String] = [:]
        for (p, m) in dict { raw[p.rawValue] = m }
        UserDefaults.standard.set(raw, forKey: key)
    }
}

// MARK: - Store 2: IPA Workspace, Direct App Installer, Export Vault & Undo (v7.1)
@Observable
@MainActor
final class IPAWorkspaceStore {
    var summary: IPAWorkspaceSummary?
    var appIconImage: UIImage?
    var exportedIPAs: [ExportedIPAItem] = []
    var isBusy = false
    var busyTitle = ""
    var busyProgress: Double = 0
    var busyDetail = ""
    var alertMessage: String?
    var toast: ToastBannerData?
    var changeLog: [String] = []
    var pinnedFilesForAI: [String] = []
    var scannedBinaryURLs: [String] = []
    var includeBinaryURLsInAI = false
    var includeEntitlementsInAI = false
    var isScanningBinary = false
    var iconRefreshID = UUID()
    var compressOnExport: Bool = true
    private(set) var undoStack: [UndoStep] = []

    var canUndo: Bool { !undoStack.isEmpty }
    var undoCount: Int { undoStack.count }
    var latestUndoLabel: String? { undoStack.last?.label }

    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var installBgTaskID: UIBackgroundTaskIdentifier = .invalid
    private let maxUndoSteps = 10

    private let compressKey = "IPAStudio_Compress"
    private let lastSourceNameKey = "IPAStudio_v55_LastSource"
    private let lastSourceSizeKey = "IPAStudio_v55_LastSize"
    private let lastSourceSHAKey = "IPAStudio_v55_LastSHA"

    nonisolated var documentsDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    nonisolated var workspaceDir: URL {
        documentsDir.appendingPathComponent("ActiveIPAWorkspace", isDirectory: true)
    }

    nonisolated var undoBackupDir: URL {
        documentsDir.appendingPathComponent("UndoBackup_v65", isDirectory: true)
    }

    nonisolated var exportsDir: URL {
        let dir = documentsDir.appendingPathComponent("ExportedIPAs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    init() {
        if UserDefaults.standard.object(forKey: compressKey) != nil {
            compressOnExport = UserDefaults.standard.bool(forKey: compressKey)
        }
        AttachmentProcessor.cleanupOldCache(olderThanHours: 48)
        Task {
            await restoreExistingWorkspaceIfNeeded()
            refreshExportedIPAs()
        }
    }

    func setCompressOnExport(_ value: Bool) {
        compressOnExport = value
        UserDefaults.standard.set(value, forKey: compressKey)
    }

    func showToast(_ text: String, isError: Bool = false) {
        toastTask?.cancel()
        withAnimation(.snappy) {
            toast = ToastBannerData(text: text, isError: isError)
        }
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2500))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy) { self?.toast = nil }
        }
    }

    private func applySummary(_ analyzed: IPAWorkspaceSummary) {
        summary = analyzed
        if let data = analyzed.iconPNGData {
            appIconImage = UIImage(data: data)
        } else {
            appIconImage = nil
        }
    }

    private func restoreExistingWorkspaceIfNeeded() async {
        let root = workspaceDir
        let srcName = UserDefaults.standard.string(forKey: lastSourceNameKey) ?? "Restored.ipa"
        let origSize = Int64(UserDefaults.standard.integer(forKey: lastSourceSizeKey))
        let sha = UserDefaults.standard.string(forKey: lastSourceSHAKey) ?? "N/A"

        let analyzed: IPAWorkspaceSummary? = await Task.detached(priority: .utility) {
            let payloadDir = root.appendingPathComponent("Payload")
            guard FileManager.default.fileExists(atPath: payloadDir.path) else { return nil }
            return try? Self.analyzeWorkspace(root: root, sourceName: srcName, originalSize: origSize, shaShort: sha)
        }.value

        if let analyzed { applySummary(analyzed) }
    }

    // MARK: - Exported IPAs Manager
    func refreshExportedIPAs() {
        let dir = exportsDir
        Task {
            let list = await Task.detached(priority: .utility) { () -> [ExportedIPAItem] in
                let fm = FileManager.default
                guard let files = try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
                ) else { return [] }
                return files
                    .filter { $0.pathExtension.lowercased() == "ipa" }
                    .map { url in
                        let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                        return ExportedIPAItem(
                            url: url,
                            fileName: url.lastPathComponent,
                            sizeBytes: Int64(vals?.fileSize ?? 0),
                            createdAt: vals?.contentModificationDate ?? Date()
                        )
                    }
                    .sorted { $0.createdAt > $1.createdAt }
            }.value
            exportedIPAs = list
        }
    }

    func deleteExportedIPA(_ item: ExportedIPAItem) {
        try? FileManager.default.removeItem(at: item.url)
        exportedIPAs.removeAll { $0.id == item.id }
        Haptics.light()
        showToast("Đã xóa \(item.fileName)")
    }

    func clearExportedIPAs() {
        let dir = exportsDir
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for f in files { try? fm.removeItem(at: f) }
            }
        }
        exportedIPAs = []
        Haptics.medium()
        showToast("Đã dọn toàn bộ kho IPA đã xuất")
    }

    // MARK: - Multi-Level Async Undo Stack (Up to 10 Steps)
    nonisolated static func createUndoStep(label: String, for targets: [URL], rootBackupDir: URL) -> UndoStep? {
        let fm = FileManager.default
        let stepID = UUID()
        let stepFolder = rootBackupDir.appendingPathComponent(stepID.uuidString, isDirectory: true)
        try? fm.createDirectory(at: stepFolder, withIntermediateDirectories: true)

        var entries: [UndoSnapshotEntry] = []
        for (i, target) in targets.enumerated() {
            if fm.fileExists(atPath: target.path) {
                let backup = stepFolder.appendingPathComponent("bak_\(i)_\(target.lastPathComponent)")
                if (try? fm.copyItem(at: target, to: backup)) != nil {
                    entries.append(UndoSnapshotEntry(targetURL: target, backupURL: backup, existedBefore: true))
                }
            } else {
                entries.append(UndoSnapshotEntry(targetURL: target, backupURL: nil, existedBefore: false))
            }
        }
        guard !entries.isEmpty else {
            try? fm.removeItem(at: stepFolder)
            return nil
        }
        return UndoStep(id: stepID, label: label, stepFolder: stepFolder, entries: entries)
    }

    func pushUndoStep(_ step: UndoStep?) {
        guard let step else { return }
        undoStack.append(step)
        while undoStack.count > maxUndoSteps {
            let dropped = undoStack.removeFirst()
            let folder = dropped.stepFolder
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: folder)
            }
        }
    }

    func performUndo() {
        guard let step = undoStack.popLast() else { return }
        let entries = step.entries
        let folder = step.stepFolder
        let label = step.label

        Task {
            await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                for entry in entries.reversed() {
                    if fm.fileExists(atPath: entry.targetURL.path) {
                        try? fm.removeItem(at: entry.targetURL)
                    }
                    if entry.existedBefore, let backup = entry.backupURL, fm.fileExists(atPath: backup.path) {
                        try? fm.createDirectory(at: entry.targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? fm.copyItem(at: backup, to: entry.targetURL)
                    }
                }
                try? fm.removeItem(at: folder)
            }.value

            changeLog.insert("↩️ Hoàn tác: \(label)", at: 0)
            iconRefreshID = UUID()
            refreshWorkspace()
            Haptics.medium()
            showToast("Đã hoàn tác: \(label)")
        }
    }

    // MARK: - Import & Analyze IPA
    func importIPA(from pickedURL: URL) {
        let ext = pickedURL.pathExtension.lowercased()
        guard ext == "ipa" || ext == "zip" else {
            showToast("Vui lòng chọn đúng file đuôi .ipa", isError: true)
            return
        }

        let sourceName = pickedURL.lastPathComponent
        let destRoot = workspaceDir
        let ubDir = undoBackupDir
        isBusy = true
        busyTitle = "Đang giải nén \(sourceName)"
        busyProgress = 0.05
        busyDetail = "Đọc cấu trúc ZIP..."

        Task {
            do {
                let (originalSize, sha) = await Task.detached(priority: .userInitiated) {
                    let needsScope = pickedURL.startAccessingSecurityScopedResource()
                    defer { if needsScope { pickedURL.stopAccessingSecurityScopedResource() } }
                    let size = (try? FileManager.default.attributesOfItem(atPath: pickedURL.path)[.size] as? Int64) ?? 0
                    let hash = Self.computeShortSHA256Sync(url: pickedURL)
                    return (size, hash)
                }.value

                try await Task.detached(priority: .userInitiated) {
                    let needsScope = pickedURL.startAccessingSecurityScopedResource()
                    defer { if needsScope { pickedURL.stopAccessingSecurityScopedResource() } }
                    try? FileManager.default.removeItem(at: ubDir)
                    try ZIPArchive.extract(ipaURL: pickedURL, to: destRoot) { prog, fileName in
                        Task { @MainActor [weak self] in
                            self?.busyProgress = prog
                            self?.busyDetail = fileName
                        }
                    }
                }.value

                busyTitle = "Đang phân tích IPA..."
                busyDetail = "Soi Info.plist, Mach-O & Entitlements"
                let analyzed = try await Task.detached(priority: .userInitiated) {
                    try Self.analyzeWorkspace(root: destRoot, sourceName: sourceName, originalSize: originalSize, shaShort: sha)
                }.value

                UserDefaults.standard.set(sourceName, forKey: lastSourceNameKey)
                UserDefaults.standard.set(Int(originalSize), forKey: lastSourceSizeKey)
                UserDefaults.standard.set(sha, forKey: lastSourceSHAKey)

                applySummary(analyzed)
                pinnedFilesForAI = []
                scannedBinaryURLs = []
                includeBinaryURLsInAI = false
                includeEntitlementsInAI = false
                undoStack = []
                iconRefreshID = UUID()
                changeLog = ["Đã mở gói: \(sourceName)"]
                isBusy = false
                Haptics.success()
                showToast("Đã mở \(analyzed.displayName)")
            } catch {
                isBusy = false
                Haptics.error()
                alertMessage = error.localizedDescription
            }
        }
    }

    func refreshWorkspace() {
        guard let current = summary else { return }
        let root = current.workspaceRoot
        let srcName = current.sourceFileName
        let origSize = current.originalIPASize
        let sha = current.sha256Short
        Task {
            if let analyzed = try? await Task.detached(priority: .userInitiated, operation: {
                try Self.analyzeWorkspace(root: root, sourceName: srcName, originalSize: origSize, shaShort: sha)
            }).value {
                applySummary(analyzed)
            }
        }
    }

    func scanBinaryStrings() {
        guard let execURL = summary?.machO?.executableURL, !isScanningBinary else { return }
        isScanningBinary = true
        Task {
            let urls = await Task.detached(priority: .userInitiated) {
                BinaryStringsScanner.scanURLs(binaryURL: execURL, maxResults: 150)
            }.value
            scannedBinaryURLs = urls
            isScanningBinary = false
            Haptics.light()
        }
    }

    nonisolated private static func computeShortSHA256Sync(url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "N/A" }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = (try? handle.read(upToCount: 1_048_576)) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func analyzeWorkspace(root: URL, sourceName: String, originalSize: Int64, shaShort: String) throws -> IPAWorkspaceSummary {
        let fm = FileManager.default
        let payloadDir = root.appendingPathComponent("Payload")
        guard let payloadItems = try? fm.contentsOfDirectory(at: payloadDir, includingPropertiesForKeys: nil),
              let appBundle = payloadItems.first(where: { $0.pathExtension.lowercased() == "app" }) else {
            throw ZIPArchiveError.invalidArchive("Không tìm thấy thư mục Payload/*.app bên trong")
        }

        let infoURL = appBundle.appendingPathComponent("Info.plist")
        let plist = PlistHelper.readDict(url: infoURL) ?? [:]

        let displayName = (plist["CFBundleDisplayName"] as? String)
            ?? (plist["CFBundleName"] as? String)
            ?? appBundle.deletingPathExtension().lastPathComponent
        let bundleID = (plist["CFBundleIdentifier"] as? String) ?? "unknown.bundle.id"
        let version = (plist["CFBundleShortVersionString"] as? String) ?? "1.0"
        let buildNumber = (plist["CFBundleVersion"] as? String) ?? "1"
        let minOS = (plist["MinimumOSVersion"] as? String) ?? "N/A"
        let execName = (plist["CFBundleExecutable"] as? String) ?? appBundle.deletingPathExtension().lastPathComponent
        let fileSharing = (plist["UIFileSharingEnabled"] as? Bool) ?? false
        let hasDeviceLimit = plist["UISupportedDevices"] != nil
        let schemes = PlistHelper.extractURLSchemes(from: infoURL)
        let removableLproj = LocalizationCleaner.removableURLs(in: appBundle).count

        let plugInsDir = appBundle.appendingPathComponent("PlugIns")
        let plugins = (try? fm.contentsOfDirectory(atPath: plugInsDir.path)) ?? []
        let fwDir = appBundle.appendingPathComponent("Frameworks")
        let frameworks = (try? fm.contentsOfDirectory(atPath: fwDir.path))?.sorted() ?? []
        let hasWatch = fm.fileExists(atPath: appBundle.appendingPathComponent("Watch").path)
        let hasCodeSig = fm.fileExists(atPath: appBundle.appendingPathComponent("_CodeSignature").path)

        var fileCount = 0
        if let e = fm.enumerator(atPath: appBundle.path) {
            while e.nextObject() != nil { fileCount += 1 }
        }

        let execURL = appBundle.appendingPathComponent(execName)
        let machO = MachOInspector.inspect(binaryURL: execURL)
        let provSummary = PlistHelper.parseEmbeddedProvisionSummary(appBundleURL: appBundle)

        let appItems = (try? fm.contentsOfDirectory(at: appBundle, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let iconURL = appItems
            .filter { $0.pathExtension.lowercased() == "png" && $0.lastPathComponent.lowercased().contains("icon") }
            .sorted {
                let s1 = (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let s2 = (try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return s1 > s2
            }
            .first
        let iconData = iconURL.flatMap { try? Data(contentsOf: $0) }

        return IPAWorkspaceSummary(
            sourceFileName: sourceName,
            originalIPASize: originalSize,
            workspaceRoot: root,
            appBundleURL: appBundle,
            infoPlistURL: infoURL,
            displayName: displayName,
            bundleID: bundleID,
            version: version,
            buildNumber: buildNumber,
            minOS: minOS,
            executableName: execName,
            fileSharingEnabled: fileSharing,
            hasSupportedDevicesLimit: hasDeviceLimit,
            hasPlugIns: !plugins.isEmpty,
            hasWatchDir: hasWatch,
            hasCodeSignature: hasCodeSig,
            urlSchemes: schemes,
            urlSchemeCount: schemes.count,
            removableLprojCount: removableLproj,
            pluginNames: plugins,
            frameworkNames: frameworks,
            totalFilesCount: fileCount,
            provisionSummary: provSummary,
            machO: machO,
            sha256Short: shaShort,
            iconPath: iconURL,
            iconPNGData: iconData
        )
    }

    // MARK: - Mod Tools v7.1
    func injectDylibIntoBinary(dylibURL: URL, weakLoad: Bool) {
        guard let sum = summary else { return }
        let execURL = sum.appBundleURL.appendingPathComponent(sum.executableName)
        let sigURL = sum.appBundleURL.appendingPathComponent("_CodeSignature")
        let backupDir = undoBackupDir
        let appBundle = sum.appBundleURL
        let execName = sum.executableName
        let dylibName = dylibURL.lastPathComponent

        isBusy = true
        busyTitle = "Đang inject \(dylibName)"
        busyProgress = 0.5
        busyDetail = "Ghi lệnh LC_LOAD_DYLIB vào header Mach-O..."

        Task {
            do {
                let (step, msg) = try await Task.detached(priority: .userInitiated) {
                    let s = Self.createUndoStep(label: "Inject \(dylibName)", for: [execURL, sigURL], rootBackupDir: backupDir)
                    let message = try MachODylibInjector.inject(dylibSourceURL: dylibURL, into: appBundle, executableName: execName, weakLoad: weakLoad)
                    return (s, message)
                }.value

                pushUndoStep(step)
                isBusy = false
                changeLog.insert("✓ \(msg)", at: 0)
                refreshWorkspace()
                Haptics.medium()
                showToast(msg)
            } catch {
                isBusy = false
                Haptics.error()
                alertMessage = error.localizedDescription
            }
        }
    }

    func removeFrameworkItem(named itemName: String) {
        guard let sum = summary else { return }
        let target = sum.appBundleURL.appendingPathComponent("Frameworks").appendingPathComponent(itemName)
        let backupDir = undoBackupDir

        Task {
            do {
                let step = try await Task.detached(priority: .userInitiated) { () -> UndoStep? in
                    guard FileManager.default.fileExists(atPath: target.path) else { return nil }
                    let s = Self.createUndoStep(label: "Xóa Frameworks/\(itemName)", for: [target], rootBackupDir: backupDir)
                    try FileManager.default.removeItem(at: target)
                    return s
                }.value
                if let step {
                    pushUndoStep(step)
                    changeLog.insert("✓ Đã xóa Frameworks/\(itemName)", at: 0)
                    refreshWorkspace()
                    Haptics.light()
                    showToast("Đã xóa \(itemName)")
                }
            } catch {
                Haptics.error()
                alertMessage = "Không xóa được \(itemName): \(error.localizedDescription)"
            }
        }
    }

    func enableIPadFullScreenSupport() {
        guard let sum = summary else { return }
        let infoURL = sum.infoPlistURL
        let backupDir = undoBackupDir

        Task {
            do {
                let step = try await Task.detached(priority: .userInitiated) {
                    guard var dict = PlistHelper.readDict(url: infoURL) else {
                        throw ZIPArchiveError.ioFailed("Không đọc được Info.plist")
                    }
                    let s = Self.createUndoStep(label: "Mở khóa iPad toàn màn hình", for: [infoURL], rootBackupDir: backupDir)
                    dict["UIDeviceFamily"] = [1, 2]
                    dict["UIRequiresFullScreen"] = false
                    dict.removeValue(forKey: "UISupportedDevices")
                    try PlistHelper.writeDict(dict, to: infoURL)
                    return s
                }.value

                pushUndoStep(step)
                changeLog.insert("✓ Đã bật hỗ trợ iPad toàn màn hình", at: 0)
                refreshWorkspace()
                Haptics.medium()
                showToast("Đã bật hỗ trợ iPad toàn màn hình")
            } catch {
                alertMessage = error.localizedDescription
            }
        }
    }

    func updateURLSchemes(_ newSchemes: [String]) {
        guard let sum = summary else { return }
        let infoURL = sum.infoPlistURL
        let backupDir = undoBackupDir
        let cleaned = newSchemes
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        Task {
            do {
                let step = try await Task.detached(priority: .userInitiated) {
                    guard var dict = PlistHelper.readDict(url: infoURL) else {
                        throw ZIPArchiveError.ioFailed("Không đọc được Info.plist")
                    }
                    let s = Self.createUndoStep(label: "Cập nhật URL Schemes", for: [infoURL], rootBackupDir: backupDir)
                    if cleaned.isEmpty {
                        dict.removeValue(forKey: "CFBundleURLTypes")
                    } else {
                        dict["CFBundleURLTypes"] = [[
                            "CFBundleTypeRole": "Editor",
                            "CFBundleURLName": (dict["CFBundleIdentifier"] as? String) ?? "app.scheme",
                            "CFBundleURLSchemes": cleaned
                        ]]
                    }
                    try PlistHelper.writeDict(dict, to: infoURL)
                    return s
                }.value

                pushUndoStep(step)
                changeLog.insert("✓ Đã lưu \(cleaned.count) URL Schemes", at: 0)
                refreshWorkspace()
                Haptics.success()
                showToast("Đã cập nhật \(cleaned.count) URL Schemes")
            } catch {
                Haptics.error()
                alertMessage = "Lỗi lưu URL Schemes: \(error.localizedDescription)"
            }
        }
    }

    func stripUnusedLocalizations() {
        guard let sum = summary else { return }
        let appBundle = sum.appBundleURL
        let backupDir = undoBackupDir

        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> (step: UndoStep?, count: Int, freed: Int64) in
                let targets = LocalizationCleaner.removableURLs(in: appBundle)
                guard !targets.isEmpty else { return (nil, 0, 0) }
                let s = Self.createUndoStep(label: "Xóa \(targets.count) ngôn ngữ .lproj", for: targets, rootBackupDir: backupDir)
                var totalFreed: Int64 = 0
                var removedCount = 0
                for url in targets {
                    totalFreed += LocalizationCleaner.folderSize(url)
                    if (try? FileManager.default.removeItem(at: url)) != nil {
                        removedCount += 1
                    }
                }
                return (s, removedCount, totalFreed)
            }.value

            guard result.count > 0 else {
                showToast("Không có gói ngôn ngữ thừa (.lproj)")
                return
            }
            pushUndoStep(result.step)
            let freedStr = ByteCountFormatter.string(fromByteCount: result.freed, countStyle: .file)
            changeLog.insert("✓ Đã xóa \(result.count) gói ngôn ngữ (giảm \(freedStr))", at: 0)
            refreshWorkspace()
            Haptics.medium()
            showToast("Đã dọn \(result.count) .lproj (tiết kiệm \(freedStr))")
        }
    }

    func applyManualEdits(name: String, bundleID: String, version: String, minOS: String, fileSharing: Bool, removeDeviceLimit: Bool) {
        guard let sum = summary else { return }
        let infoURL = sum.infoPlistURL
        let backupDir = undoBackupDir

        Task {
            do {
                let step = try await Task.detached(priority: .userInitiated) {
                    guard var dict = PlistHelper.readDict(url: infoURL) else {
                        throw ZIPArchiveError.ioFailed("Không đọc được Info.plist")
                    }
                    let s = Self.createUndoStep(label: "Sửa Info.plist", for: [infoURL], rootBackupDir: backupDir)
                    dict["CFBundleDisplayName"] = name
                    dict["CFBundleName"] = name
                    dict["CFBundleIdentifier"] = bundleID
                    dict["CFBundleShortVersionString"] = version
                    if !minOS.isEmpty && minOS != "N/A" { dict["MinimumOSVersion"] = minOS }
                    dict["UIFileSharingEnabled"] = fileSharing
                    dict["LSSupportsOpeningDocumentsInPlace"] = fileSharing
                    if removeDeviceLimit { dict.removeValue(forKey: "UISupportedDevices") }
                    try PlistHelper.writeDict(dict, to: infoURL)
                    return s
                }.value

                pushUndoStep(step)
                changeLog.insert("✓ Đã lưu Info.plist (\(name) • \(bundleID))", at: 0)
                refreshWorkspace()
                Haptics.medium()
                showToast("Đã lưu Info.plist")
            } catch {
                Haptics.error()
                alertMessage = "Lỗi lưu Info.plist: \(error.localizedDescription)"
            }
        }
    }

    func removeFolderFromApp(_ folderName: String) {
        guard let sum = summary else { return }
        let target = sum.appBundleURL.appendingPathComponent(folderName)
        let backupDir = undoBackupDir

        Task {
            do {
                let step = try await Task.detached(priority: .userInitiated) { () -> UndoStep? in
                    guard FileManager.default.fileExists(atPath: target.path) else { return nil }
                    let s = Self.createUndoStep(label: "Xóa \(folderName)", for: [target], rootBackupDir: backupDir)
                    try FileManager.default.removeItem(at: target)
                    return s
                }.value

                if let step {
                    pushUndoStep(step)
                    changeLog.insert("✓ Đã xóa \(folderName)", at: 0)
                    refreshWorkspace()
                    Haptics.light()
                    showToast("Đã xóa \(folderName)")
                }
            } catch {
                alertMessage = "Không xóa được \(folderName): \(error.localizedDescription)"
            }
        }
    }

    func cleanAllForSideload() {
        guard let sum = summary else { return }
        let appBundle = sum.appBundleURL
        let infoURL = sum.infoPlistURL
        let backupDir = undoBackupDir

        Task {
            let (step, note) = await Task.detached(priority: .userInitiated) { () -> (UndoStep?, String) in
                let fm = FileManager.default
                let targets = ["PlugIns", "Watch", "_CodeSignature"].map { appBundle.appendingPathComponent($0) } + [infoURL]
                let s = Self.createUndoStep(label: "Tối ưu Sideload", for: targets, rootBackupDir: backupDir)

                var removed: [String] = []
                for dir in ["PlugIns", "Watch", "_CodeSignature"] {
                    let target = appBundle.appendingPathComponent(dir)
                    if fm.fileExists(atPath: target.path) {
                        try? fm.removeItem(at: target)
                        removed.append(dir)
                    }
                }
                if var dict = PlistHelper.readDict(url: infoURL) {
                    dict["UIFileSharingEnabled"] = true
                    dict["LSSupportsOpeningDocumentsInPlace"] = true
                    dict.removeValue(forKey: "UISupportedDevices")
                    try? PlistHelper.writeDict(dict, to: infoURL)
                }
                let text = removed.isEmpty
                    ? "Đã bật FileSharing & gỡ giới hạn thiết bị"
                    : "Đã xóa \(removed.joined(separator: ", ")) & tối ưu Info.plist"
                return (s, text)
            }.value

            pushUndoStep(step)
            changeLog.insert("✓ \(note)", at: 0)
            refreshWorkspace()
            Haptics.medium()
            showToast("Đã tối ưu Sideload xong")
        }
    }

    func applyCloneSchemeFix() {
        guard let sum = summary else { return }
        let infoURL = sum.infoPlistURL
        let fallbackBID = sum.bundleID
        let fallbackName = sum.displayName
        let backupDir = undoBackupDir

        Task {
            do {
                let step = try await Task.detached(priority: .userInitiated) {
                    guard var dict = PlistHelper.readDict(url: infoURL) else {
                        throw ZIPArchiveError.ioFailed("Không đọc được Info.plist")
                    }
                    let s = Self.createUndoStep(label: "Nhân bản Bundle ID", for: [infoURL], rootBackupDir: backupDir)
                    let currentBID = (dict["CFBundleIdentifier"] as? String) ?? fallbackBID
                    if !currentBID.hasSuffix(".clone") {
                        dict["CFBundleIdentifier"] = currentBID + ".clone"
                    }
                    let currentName = (dict["CFBundleDisplayName"] as? String) ?? fallbackName
                    if !currentName.contains("Clone") {
                        dict["CFBundleDisplayName"] = currentName + " Clone"
                        dict["CFBundleName"] = currentName + " Clone"
                    }
                    if var urlTypes = dict["CFBundleURLTypes"] as? [[String: Any]] {
                        for i in urlTypes.indices {
                            if let schemes = urlTypes[i]["CFBundleURLSchemes"] as? [String] {
                                urlTypes[i]["CFBundleURLSchemes"] = schemes.map { $0.hasSuffix("-clone") ? $0 : "\($0)-clone" }
                            }
                        }
                        dict["CFBundleURLTypes"] = urlTypes
                    }
                    try PlistHelper.writeDict(dict, to: infoURL)
                    return s
                }.value

                pushUndoStep(step)
                changeLog.insert("✓ Đã nhân bản Bundle ID & URL Schemes", at: 0)
                refreshWorkspace()
                Haptics.medium()
                showToast("Đã nhân bản Bundle ID & URL Schemes")
            } catch {
                alertMessage = "Lỗi sửa Clone: \(error.localizedDescription)"
            }
        }
    }

    func applyBypassForceUpdate() {
        guard let sum = summary else { return }
        let infoURL = sum.infoPlistURL
        let backupDir = undoBackupDir

        Task {
            do {
                let step = try await Task.detached(priority: .userInitiated) {
                    guard var dict = PlistHelper.readDict(url: infoURL) else {
                        throw ZIPArchiveError.ioFailed("Không đọc được Info.plist")
                    }
                    let s = Self.createUndoStep(label: "Giả lập Version 99.9.9", for: [infoURL], rootBackupDir: backupDir)
                    dict["CFBundleShortVersionString"] = "99.9.9"
                    dict["CFBundleVersion"] = "99999"
                    try PlistHelper.writeDict(dict, to: infoURL)
                    return s
                }.value

                pushUndoStep(step)
                changeLog.insert("✓ Đã giả lập phiên bản 99.9.9 (99999)", at: 0)
                refreshWorkspace()
                Haptics.medium()
                showToast("Đã nâng phiên bản giả lập 99.9.9")
            } catch {
                alertMessage = "Lỗi sửa phiên bản: \(error.localizedDescription)"
            }
        }
    }

    func replaceAppIconsBatch(with imageURL: URL) {
        guard let sum = summary else { return }
        let appBundle = sum.appBundleURL

        Task {
            do {
                let count = try await Task.detached(priority: .userInitiated) {
                    try AppIconBatchReplacer.replaceAllIcons(in: appBundle, with: imageURL)
                }.value

                iconRefreshID = UUID()
                if count > 0 {
                    changeLog.insert("✓ Đã thay \(count) file AppIcon", at: 0)
                    refreshWorkspace()
                    Haptics.medium()
                    showToast("Đã thay \(count) ảnh AppIcon")
                } else {
                    alertMessage = "Không tìm thấy file AppIcon*.png trực tiếp trong .app (app có thể lưu icon trong Assets.car)."
                }
            } catch {
                alertMessage = error.localizedDescription
            }
        }
    }

    /// Đóng gói & Cài đặt thẳng ứng dụng về iPhone (v7.1)
    func installEditedApp(
        using certificate: CertificateProfile,
        embedProvision: Bool,
        syncFixedBundleID: Bool,
        installMethod: DirectInstallMethod,
        signingServerURL: String
    ) {
        guard let sum = summary else { return }
        let safeBase = sum.displayName
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        let outURL = exportsDir.appendingPathComponent("\(safeBase)_Install.ipa")
        let root = sum.workspaceRoot
        let appBundle = sum.appBundleURL
        let infoURL = sum.infoPlistURL
        let compress = compressOnExport
        let backupDir = undoBackupDir
        let trimmedServer = signingServerURL.trimmingCharacters(in: .whitespacesAndNewlines)

        isBusy = true
        busyTitle = installMethod == .shareIPA
            ? "Đang xuất \(safeBase).ipa"
            : "Đang chuẩn bị cài \(sum.displayName)"
        busyProgress = 0.05
        busyDetail = "Xác thực chứng chỉ \(certificate.displayName)..."

        Task {
            do {
                let (certStep, certNote, activeBundleID) = try await Task.detached(priority: .userInitiated) { () -> (UndoStep?, String, String) in
                    let fm = FileManager.default
                    let p12URL = CertificateValidator.storedP12URL(for: certificate)
                    let provSrcURL = CertificateValidator.storedProvisionURL(for: certificate)
                    guard let pwd = KeychainStore.read(account: certificate.keychainPasswordAccount),
                          let p12Data = try? Data(contentsOf: p12URL) else {
                        throw CertificateError.missingP12
                    }
                    _ = try CertificateValidator.verifyP12(data: p12Data, password: pwd)

                    var targets: [URL] = []
                    let embeddedProvDest = appBundle.appendingPathComponent("embedded.mobileprovision")
                    if embedProvision { targets.append(embeddedProvDest) }
                    if syncFixedBundleID, certificate.provision.fixedBundleID != nil {
                        targets.append(infoURL)
                    }
                    let s = targets.isEmpty ? nil : Self.createUndoStep(
                        label: "Áp chứng chỉ \(certificate.displayName)",
                        for: targets,
                        rootBackupDir: backupDir
                    )

                    if embedProvision, fm.fileExists(atPath: provSrcURL.path) {
                        if fm.fileExists(atPath: embeddedProvDest.path) {
                            try? fm.removeItem(at: embeddedProvDest)
                        }
                        try fm.copyItem(at: provSrcURL, to: embeddedProvDest)
                    }

                    var finalBID = sum.bundleID
                    if syncFixedBundleID, let fixedID = certificate.provision.fixedBundleID,
                       var dict = PlistHelper.readDict(url: infoURL) {
                        dict["CFBundleIdentifier"] = fixedID
                        try PlistHelper.writeDict(dict, to: infoURL)
                        finalBID = fixedID
                    }

                    return (s, "Chứng chỉ: \(certificate.displayName) (\(certificate.provision.teamIdentifier))", finalBID)
                }.value

                let usesOnDeviceSign = (installMethod == .directInstall)
                let usesRemoteOTA = (installMethod == .otaSigningServer)

                // Nếu chọn Cài thẳng về máy (Tự động) -> ký thật ngay trên iPhone bằng ZsignSwift trước khi đóng gói IPA
                if usesOnDeviceSign {
                    guard let pwd = KeychainStore.read(account: certificate.keychainPasswordAccount) else {
                        throw CertificateError.emptyPassword
                    }
                    busyTitle = "Đang ký \(sum.displayName) trên máy..."
                    busyProgress = 0.25
                    busyDetail = "Đang ký Mach-O & tạo chữ ký số..."

                    let p12URL = CertificateValidator.storedP12URL(for: certificate)
                    let provURL = CertificateValidator.storedProvisionURL(for: certificate)
                    try await Task.detached(priority: .userInitiated) {
                        try await DirectAppInstaller.signOnDevice(
                            appBundleURL: appBundle,
                            p12URL: p12URL,
                            provisionURL: provURL,
                            password: pwd,
                            embedProvision: embedProvision
                        )
                    }.value
                }

                busyTitle = "Đang đóng gói \(sum.displayName)..."
                try await Task.detached(priority: .userInitiated) {
                    try ZIPArchive.pack(sourceDir: root, to: outURL, compressFiles: compress) { prog, fileName in
                        Task { @MainActor [weak self] in
                            self?.busyProgress = usesOnDeviceSign ? (0.35 + prog * 0.55) : (prog * (usesRemoteOTA ? 0.60 : 0.90))
                            self?.busyDetail = fileName
                        }
                    }
                }.value

                pushUndoStep(certStep)
                changeLog.insert("✓ Đã ký & đóng gói \(sum.displayName) • \(certNote)", at: 0)
                refreshWorkspace()
                refreshExportedIPAs()

                // 1. Chỉ xuất file .IPA
                if installMethod == .shareIPA {
                    isBusy = false
                    Haptics.success()
                    showToast("Đã xuất \(outURL.lastPathComponent)")
                    NativeShareHelper.share(url: outURL)
                    return
                }

                // 2. Cài thẳng về máy (Mặc định): ký trên máy + phát cục bộ 127.0.0.1 + manifest HTTPS từ Cloudflare Worker
                if usesOnDeviceSign {
                    busyTitle = "Đang mở hộp thoại cài đặt..."
                    busyProgress = 0.95
                    busyDetail = "Khởi chạy máy chủ nội bộ..."

                    let port = try await LocalIPAServer.shared.startServing(
                        ipaURL: outURL,
                        bundleID: activeBundleID,
                        version: sum.version,
                        displayName: sum.displayName
                    )
                    let ipaLocalURL = "http://127.0.0.1:\(port)/app.ipa"

                    guard let installURL = DirectAppInstaller.buildSemiLocalITMSURL(
                        localIPAURL: ipaLocalURL,
                        bundleID: activeBundleID,
                        version: sum.version,
                        displayName: sum.displayName
                    ) else {
                        throw NSError(
                            domain: "DirectAppInstaller",
                            code: 500,
                            userInfo: [NSLocalizedDescriptionKey: "Không tạo được đường dẫn itms-services:// hợp lệ."]
                        )
                    }

                    if self.installBgTaskID != .invalid {
                        UIApplication.shared.endBackgroundTask(self.installBgTaskID)
                        self.installBgTaskID = .invalid
                    }
                    self.installBgTaskID = UIApplication.shared.beginBackgroundTask(withName: "LocalIPAInstall") { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self, self.installBgTaskID != .invalid else { return }
                            UIApplication.shared.endBackgroundTask(self.installBgTaskID)
                            self.installBgTaskID = .invalid
                        }
                    }

                    isBusy = false
                    Haptics.success()
                    showToast("Đang bật hộp thoại cài đặt app về máy...")

                    let opened = await UIApplication.shared.open(installURL)
                    if !opened {
                        if self.installBgTaskID != .invalid {
                            UIApplication.shared.endBackgroundTask(self.installBgTaskID)
                            self.installBgTaskID = .invalid
                        }
                        alertMessage = "Không mở được hộp thoại cài đặt iOS (\(installURL.absoluteString))."
                    }
                    return
                }

                // 3. Ký qua Server HTTPS riêng (tùy chọn nâng cao)
                if usesRemoteOTA {
                    guard trimmedServer.lowercased().hasPrefix("https://") else {
                        throw NSError(
                            domain: "DirectAppInstaller",
                            code: 400,
                            userInfo: [NSLocalizedDescriptionKey: "Chưa có URL Server ký HTTPS. Hãy vào mục Chứng chỉ và dán URL server (https://...)."]
                        )
                    }
                    guard let pwd = KeychainStore.read(account: certificate.keychainPasswordAccount) else {
                        throw CertificateError.emptyPassword
                    }

                    busyTitle = "Đang ký & tạo link cài \(sum.displayName)..."
                    busyProgress = 0.78
                    busyDetail = "Đang gửi .ipa & .p12 lên server zsign..."

                    let p12URL = CertificateValidator.storedP12URL(for: certificate)
                    let provURL = CertificateValidator.storedProvisionURL(for: certificate)
                    let installURL = try await DirectAppInstaller.signAndGetInstallURL(
                        ipaURL: outURL,
                        p12URL: p12URL,
                        provisionURL: provURL,
                        password: pwd,
                        bundleID: activeBundleID,
                        version: sum.version,
                        displayName: sum.displayName,
                        serverURLString: trimmedServer
                    )

                    isBusy = false
                    Haptics.success()
                    showToast("Đã ký xong! Đang mở hộp thoại cài đặt iOS...")

                    let opened = await UIApplication.shared.open(installURL)
                    if !opened {
                        alertMessage = "Không mở được hộp thoại cài đặt iOS (\(installURL.absoluteString))."
                    }
                    return
                }

                // 4. Chỉ mở TrollStore khi người dùng chủ động chọn đúng chế độ TrollStore
                if installMethod == .trollStoreLocal {
                    busyTitle = "Đang chuyển sang TrollStore..."
                    busyProgress = 0.95
                    busyDetail = "Khởi chạy máy chủ cục bộ..."

                    let port = try await LocalIPAServer.shared.startServing(
                        ipaURL: outURL,
                        bundleID: activeBundleID,
                        version: sum.version,
                        displayName: sum.displayName
                    )
                    let ipaLocalURL = "http://127.0.0.1:\(port)/app.ipa"
                    var allowed = CharacterSet.urlQueryAllowed
                    allowed.remove(charactersIn: "&=+#")
                    let encodedIPA = ipaLocalURL.addingPercentEncoding(withAllowedCharacters: allowed) ?? ipaLocalURL

                    isBusy = false

                    if let tsURL = URL(string: "apple-magnifier://install?url=\(encodedIPA)"),
                       await UIApplication.shared.open(tsURL) {
                        Haptics.success()
                        showToast("Đã gửi \(sum.displayName) sang TrollStore")
                        return
                    }

                    Haptics.error()
                    alertMessage = "Không mở được TrollStore. Hãy đổi về chế độ Cài thẳng về máy (Tự động)."
                    return
                }
            } catch {
                isBusy = false
                Haptics.error()
                alertMessage = "Lỗi ký / cài đặt: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Off-Main-Thread File Explorer Helpers
    nonisolated static func listDirectory(_ dirURL: URL, appBundleURL: URL) -> [IPAFileNode] {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey])) ?? []
        let appRootPath = appBundleURL.standardizedFileURL.path

        return items.map { url in
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            let isDir = vals?.isDirectory ?? false
            let size = Int64(vals?.fileSize ?? 0)
            let stdPath = url.standardizedFileURL.path
            var rel = stdPath
            if stdPath.hasPrefix(appRootPath) {
                rel = String(stdPath.dropFirst(appRootPath.count))
                if rel.hasPrefix("/") { rel.removeFirst() }
            }
            return IPAFileNode(url: url, name: url.lastPathComponent, relativePath: rel, isDirectory: isDir, sizeBytes: size)
        }
        .sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    nonisolated static func searchAllFiles(in appBundleURL: URL, query: String, limit: Int = 120) -> [IPAFileNode] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: appBundleURL, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) else {
            return []
        }
        let rootPath = appBundleURL.standardizedFileURL.path
        var matches: [IPAFileNode] = []

        for case let url as URL in enumerator {
            if matches.count >= limit { break }
            let name = url.lastPathComponent
            if name.localizedCaseInsensitiveContains(q) {
                let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                let isDir = vals?.isDirectory ?? false
                let size = Int64(vals?.fileSize ?? 0)
                let stdPath = url.standardizedFileURL.path
                var rel = stdPath
                if stdPath.hasPrefix(rootPath) {
                    rel = String(stdPath.dropFirst(rootPath.count))
                    if rel.hasPrefix("/") { rel.removeFirst() }
                }
                matches.append(IPAFileNode(url: url, name: name, relativePath: rel, isDirectory: isDir, sizeBytes: size))
            }
        }
        return matches
    }

    func createItem(named rawName: String, isDirectory: Bool, in folderURL: URL, onComplete: (@MainActor () -> Void)? = nil) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/"), !name.contains("..") else {
            showToast("Tên không hợp lệ", isError: true)
            return
        }
        let target = folderURL.appendingPathComponent(name)
        let backupDir = undoBackupDir

        Task {
            do {
                let step = try await Task.detached(priority: .userInitiated) {
                    let fm = FileManager.default
                    if fm.fileExists(atPath: target.path) {
                        throw ZIPArchiveError.ioFailed("Đã tồn tại \"\(name)\"")
                    }
                    let s = Self.createUndoStep(label: "Tạo \(name)", for: [target], rootBackupDir: backupDir)
                    if isDirectory {
                        try fm.createDirectory(at: target, withIntermediateDirectories: true)
                    } else {
                        try Data().write(to: target, options: .atomic)
                    }
                    return s
                }.value

                pushUndoStep(step)
                changeLog.insert("✓ Tạo \(isDirectory ? "thư mục" : "tệp"): \(name)", at: 0)
                refreshWorkspace()
                Haptics.light()
                showToast("Đã tạo \(name)")
                onComplete?()
            } catch {
                Haptics.error()
                showToast(error.localizedDescription, isError: true)
            }
        }
    }

    func renameItem(at sourceURL: URL, to rawNewName: String, onComplete: (@MainActor () -> Void)? = nil) {
        let newName = rawNewName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, !newName.contains("/"), !newName.contains("..") else {
            showToast("Tên mới không hợp lệ", isError: true)
            return
        }
        let destURL = sourceURL.deletingLastPathComponent().appendingPathComponent(newName)
        guard destURL != sourceURL else { return }
        let oldName = sourceURL.lastPathComponent
        let backupDir = undoBackupDir

        Task {
            do {
                let step = try await Task.detached(priority: .userInitiated) {
                    let fm = FileManager.default
                    if fm.fileExists(atPath: destURL.path) {
                        throw ZIPArchiveError.ioFailed("Đã tồn tại mục tên \"\(newName)\"")
                    }
                    let s = Self.createUndoStep(label: "Đổi tên \(oldName) → \(newName)", for: [sourceURL, destURL], rootBackupDir: backupDir)
                    try fm.moveItem(at: sourceURL, to: destURL)
                    return s
                }.value

                pushUndoStep(step)
                changeLog.insert("✓ Đổi tên: \(oldName) → \(newName)", at: 0)
                refreshWorkspace()
                Haptics.light()
                showToast("Đã đổi tên thành \(newName)")
                onComplete?()
            } catch {
                Haptics.error()
                showToast(error.localizedDescription, isError: true)
            }
        }
    }

    func injectFiles(_ urls: [URL], into targetDir: URL, onComplete: (@MainActor () -> Void)? = nil) {
        Task {
            let (added, firstErr) = await Task.detached(priority: .userInitiated) { () -> (Int, String?) in
                let fm = FileManager.default
                var count = 0
                var errMsg: String?
                for src in urls {
                    let dest = targetDir.appendingPathComponent(src.lastPathComponent)
                    do {
                        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                        try fm.copyItem(at: src, to: dest)
                        count += 1
                    } catch {
                        errMsg = "Không chèn được \(src.lastPathComponent): \(error.localizedDescription)"
                    }
                }
                return (count, errMsg)
            }.value

            if let firstErr { alertMessage = firstErr }
            if added > 0 {
                changeLog.insert("✓ Đã chèn \(added) tệp vào \(targetDir.lastPathComponent)", at: 0)
                refreshWorkspace()
                Haptics.light()
                showToast("Đã chèn \(added) tệp")
            }
            onComplete?()
        }
    }

    func replaceFile(at targetURL: URL, with sourceURL: URL, relativePath: String, onComplete: (@MainActor () -> Void)? = nil) {
        let backupDir = undoBackupDir
        Task {
            do {
                let step = try await Task.detached(priority: .userInitiated) {
                    let s = Self.createUndoStep(label: "Thay tệp \(targetURL.lastPathComponent)", for: [targetURL], rootBackupDir: backupDir)
                    let data = try Data(contentsOf: sourceURL)
                    try data.write(to: targetURL, options: .atomic)
                    return s
                }.value

                pushUndoStep(step)
                changeLog.insert("✓ Đã thay tệp: \(relativePath)", at: 0)
                iconRefreshID = UUID()
                refreshWorkspace()
                Haptics.medium()
                showToast("Đã thay tệp thành công")
                onComplete?()
            } catch {
                alertMessage = "Lỗi thay tệp: \(error.localizedDescription)"
            }
        }
    }

    func togglePinForAI(_ relativePath: String) {
        if let idx = pinnedFilesForAI.firstIndex(of: relativePath) {
            pinnedFilesForAI.remove(at: idx)
            Haptics.light()
            showToast("Đã bỏ ghim tệp khỏi AI")
        } else {
            pinnedFilesForAI.append(relativePath)
            Haptics.light()
            showToast("Đã ghim tệp cho AI")
        }
    }

    func clearWorkspace() {
        let ws = workspaceDir
        let ub = undoBackupDir
        UserDefaults.standard.removeObject(forKey: lastSourceNameKey)
        summary = nil
        appIconImage = nil
        pinnedFilesForAI = []
        scannedBinaryURLs = []
        includeBinaryURLsInAI = false
        includeEntitlementsInAI = false
        undoStack = []
        changeLog = []
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: ws)
            try? FileManager.default.removeItem(at: ub)
        }
        Haptics.light()
        showToast("Đã đóng workspace")
    }

    // MARK: - Off-Main-Thread System Context Builder (v7.1)
    nonisolated static func buildSystemPrompt(
        summary: IPAWorkspaceSummary?,
        depth: AIContextDepth,
        pinnedFiles: [String],
        scannedBinaryURLs: [String],
        includeBinaryURLs: Bool,
        includeEntitlements: Bool,
        customInstruction: String
    ) -> String {
        let ipaContext = buildIPAContext(
            summary: summary,
            depth: depth,
            pinnedFiles: pinnedFiles,
            scannedBinaryURLs: scannedBinaryURLs,
            includeBinaryURLs: includeBinaryURLs,
            includeEntitlements: includeEntitlements
        )
        let extra = customInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let extraBlock = extra.isEmpty ? "" : "\n\nYÊU CẦU TÙY CHỈNH CỦA NGƯỜI DÙNG:\n\(extra)"

        return """
        Bạn là chuyên gia iOS Reverse Engineering, IPA Modding và trợ lý phân tích tài liệu/mã nguồn trong TueeHub IPA Studio v7.1. Trả lời tiếng Việt ngắn gọn, rõ ràng, kỹ thuật chuẩn xác. Khi đưa mã nguồn luôn bọc bằng ```ngôn_ngữ để hiển thị đẹp.\(extraBlock)

        Dữ liệu IPA hiện tại:
        \(ipaContext)

        QUY TẮC SỬA TỰ ĐỘNG:
        Khi người dùng yêu cầu chỉnh sửa IPA, bên cạnh giải thích ngắn, xuất ĐÚNG MỘT khối ```ipa_patch chứa JSON hợp lệ:
        ```ipa_patch
        {
          "summary": "Mô tả ngắn",
          "actions": [
            {"type": "set_plist", "key": "CFBundleDisplayName", "value": "TenMoi", "valueType": "string"},
            {"type": "set_plist", "key": "UIFileSharingEnabled", "value": "true", "valueType": "bool"},
            {"type": "set_plist", "key": "UIDeviceFamily", "value": "1, 2", "valueType": "array_int"},
            {"type": "delete_plist", "key": "UISupportedDevices"},
            {"type": "delete_path", "path": "PlugIns"},
            {"type": "patch_plist_file", "path": "Sub/File.plist", "key": "Key", "value": "123", "valueType": "int"},
            {"type": "write_text_file", "path": "config.json", "content": "{...}"},
            {"type": "replace_in_file", "path": "file.txt", "find": "old", "replace": "new"}
          ]
        }
        ```
        `type`: set_plist | delete_plist | patch_plist_file | delete_path | write_text_file | replace_in_file.
        `valueType`: string | bool | int | array | array_int. `path` tính từ bên trong `.app`.
        Nếu người dùng chỉ hỏi, phân tích tệp đính kèm hoặc chat bình thường, KHÔNG xuất khối ipa_patch.
        """
    }

    nonisolated private static func buildIPAContext(
        summary: IPAWorkspaceSummary?,
        depth: AIContextDepth,
        pinnedFiles: [String],
        scannedBinaryURLs: [String],
        includeBinaryURLs: Bool,
        includeEntitlements: Bool
    ) -> String {
        guard let sum = summary else {
            return "Hiện người dùng CHƯA nhập file IPA nào."
        }
        var lines: [String] = []
        lines.append("=== IPA ĐANG MỞ ===")
        lines.append("File: \(sum.sourceFileName) (\(ByteCountFormatter.string(fromByteCount: sum.originalIPASize, countStyle: .file)))")
        lines.append("Name: \(sum.displayName) | BundleID: \(sum.bundleID) | Ver: \(sum.version) (\(sum.buildNumber)) | MinOS: \(sum.minOS)")
        lines.append("Exec: \(sum.executableName) | Files: \(sum.totalFilesCount) | FileSharing: \(sum.fileSharingEnabled) | DeviceLimit: \(sum.hasSupportedDevicesLimit) | CodeSig: \(sum.hasCodeSignature) | URLSchemes: \(sum.urlSchemes.joined(separator: ", "))")
        if !sum.pluginNames.isEmpty { lines.append("PlugIns: \(sum.pluginNames.joined(separator: ", "))") }
        if !sum.frameworkNames.isEmpty { lines.append("Frameworks (\(sum.frameworkNames.count)): \(sum.frameworkNames.prefix(30).joined(separator: ", "))") }
        if let prov = sum.provisionSummary { lines.append("Provision: \(prov)") }

        if let m = sum.machO {
            let enc = m.isEncrypted == nil ? "None" : (m.isEncrypted == true ? "ENCRYPTED(cryptid=\(m.cryptID ?? 1))" : "Decrypted(0)")
            lines.append("Mach-O: arch=\(m.architectures.joined(separator: ",")) | FairPlay=\(enc) | SDK=\(m.sdkVersion ?? "N/A") | InjectedDylibs=\(m.injectedDylibs.joined(separator: ", "))")
            if (includeEntitlements || depth == .deep), let ent = m.entitlementsXML {
                lines.append("\n=== ENTITLEMENTS ===\n\(String(ent.prefix(3500)))")
            }
        }

        if includeBinaryURLs && !scannedBinaryURLs.isEmpty {
            lines.append("\n=== URL TRÍCH TỪ MACH-O BINARY (\(scannedBinaryURLs.count)) ===")
            lines.append(scannedBinaryURLs.prefix(60).joined(separator: "\n"))
        }

        if depth == .deep {
            let topNodes = listDirectory(sum.appBundleURL, appBundleURL: sum.appBundleURL).prefix(50)
            lines.append("\n=== TỆP GỐC .APP ===")
            for n in topNodes { lines.append("- \(n.name) (\(n.formattedSize))") }

            if let xml = PlistHelper.plistToXMLString(url: sum.infoPlistURL) {
                lines.append("\n=== INFO.PLIST (XML) ===")
                lines.append(String(xml.prefix(9000)))
            }
        }

        if !pinnedFiles.isEmpty {
            lines.append("\n=== TỆP GHIM ===")
            for rel in pinnedFiles.prefix(4) {
                let fileURL = sum.appBundleURL.appendingPathComponent(rel)
                let content: String
                if fileURL.pathExtension.lowercased() == "plist", let xml = PlistHelper.plistToXMLString(url: fileURL) {
                    content = xml
                } else {
                    content = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? "(Binary)"
                }
                lines.append("--- \(rel) ---\n\(String(content.prefix(4500)))")
            }
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Store 3: AI Chat, Multi-Session Persistence & Multi-Format Attachments (v7.1)
@Observable
@MainActor
final class AIChatStore {
    var currentSessionID: UUID = UUID()
    var currentSessionTitle: String = "Cuộc trò chuyện mới"
    var sessionSummaries: [ChatSessionSummary] = []

    var messages: [AIMessage] = []
    var pendingAttachments: [ChatAttachment] = []
    var draftText: String = ""
    var isAIThinking = false
    var isProcessingAttachments = false
    var attachmentProgress: Double = 0
    var attachmentStatus = ""
    var previewQuickLookItem: QuickLookItem?
    var streamScrollTick: Int = 0

    @ObservationIgnored private let workspace: IPAWorkspaceStore
    @ObservationIgnored private let config: APIConfigStore
    @ObservationIgnored private var aiStreamTask: Task<Void, Never>?
    @ObservationIgnored private var waitTimerTask: Task<Void, Never>?
    @ObservationIgnored private var attachmentTask: Task<Void, Never>?
    @ObservationIgnored private var importGeneration = 0
    @ObservationIgnored private var queuedAttachmentSlots = 0
    @ObservationIgnored private var activeImportJobs = 0

    static let maxPendingAttachments = 10

    var pendingEstimatedTokens: Int {
        pendingAttachments.reduce(0) { $0 + $1.estimatedTokens }
    }

    var totalSessionEstimatedTokens: Int {
        messages.reduce(0) { sum, msg in
            let textTok = max(1, msg.text.count / 4)
            let attTok = msg.attachments.reduce(0) { $0 + $1.estimatedTokens }
            return sum + textTok + attTok
        }
    }

    init(workspace: IPAWorkspaceStore, config: APIConfigStore) {
        self.workspace = workspace
        self.config = config
        self.config.onCancelActiveChatRequest = { [weak self] in
            self?.stopAI(silent: true)
        }
        self.config.onNotifyToast = { [weak workspace] text, isError in
            workspace?.showToast(text, isError: isError)
        }
        Task { await loadSavedSessionsOnLaunch() }
    }

    private func loadSavedSessionsOnLaunch() async {
        let loaded = await Task.detached(priority: .utility) {
            ChatHistoryStorage.loadAllSummaries()
        }.value
        sessionSummaries = loaded
        if let latest = loaded.first {
            await switchToSession(id: latest.id, showToast: false)
        }
    }

    func refreshSessionList() {
        Task {
            let loaded = await Task.detached(priority: .utility) {
                ChatHistoryStorage.loadAllSummaries()
            }.value
            sessionSummaries = loaded
        }
    }

    func startNewSession() {
        stopAI(silent: true)
        persistCurrentSession()
        currentSessionID = UUID()
        currentSessionTitle = "Cuộc trò chuyện mới"
        messages = []
        pendingAttachments = []
        draftText = ""
        Haptics.light()
    }

    func switchToSession(id: UUID, showToast: Bool = true) async {
        stopAI(silent: true)
        persistCurrentSession()
        let loaded = await Task.detached(priority: .userInitiated) {
            ChatHistoryStorage.loadSession(id: id)
        }.value
        guard let session = loaded else { return }
        currentSessionID = session.id
        currentSessionTitle = session.title
        messages = session.messages.map { AIMessage.fromPersisted($0) }
        pendingAttachments = []
        if showToast {
            Haptics.selection()
        }
    }

    func deleteSession(id: UUID) {
        ChatHistoryStorage.deleteSession(id: id)
        sessionSummaries.removeAll { $0.id == id }
        if currentSessionID == id {
            currentSessionID = UUID()
            currentSessionTitle = "Cuộc trò chuyện mới"
            messages = []
            pendingAttachments = []
        }
        Haptics.light()
    }

    func deleteAllSavedSessions() {
        stopAI(silent: true)
        ChatHistoryStorage.deleteAllSessions()
        sessionSummaries = []
        currentSessionID = UUID()
        currentSessionTitle = "Cuộc trò chuyện mới"
        messages = []
        pendingAttachments = []
        Haptics.medium()
        workspace.showToast("Đã xóa toàn bộ lịch sử chat")
    }

    func exportCurrentSessionMarkdown() {
        guard !messages.isEmpty else {
            workspace.showToast("Chưa có nội dung để xuất", isError: true)
            return
        }
        var lines: [String] = ["# \(currentSessionTitle)\n"]
        let fmt = DateFormatter()
        fmt.dateStyle = .short
        fmt.timeStyle = .short

        for msg in messages {
            let role = msg.isUser ? "## Người dùng" : "## AI (\(msg.modelBadge ?? "Studio"))"
            lines.append("\(role) — \(fmt.string(from: msg.createdAt))")
            if !msg.attachments.isEmpty {
                let names = msg.attachments.map { "`\($0.fileName)` (\($0.formattedSize))" }.joined(separator: ", ")
                lines.append("> Đính kèm: \(names)")
            }
            lines.append(msg.text)
            lines.append("\n---\n")
        }

        let content = lines.joined(separator: "\n")
        let safeTitle = currentSessionTitle
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: " ", with: "_")
            .prefix(32)
        let outURL = AttachmentProcessor.cacheDirectory
            .appendingPathComponent("Chat_\(safeTitle).md")
        do {
            try Data(content.utf8).write(to: outURL, options: .atomic)
            Haptics.success()
            NativeShareHelper.share(url: outURL)
        } catch {
            workspace.showToast("Không xuất được hội thoại", isError: true)
        }
    }

    private func persistCurrentSession() {
        let finishedMessages = messages.filter { !$0.isStreaming }
        guard !finishedMessages.isEmpty else { return }

        if currentSessionTitle == "Cuộc trò chuyện mới",
           let firstUser = finishedMessages.first(where: { $0.isUser }) {
            let clean = firstUser.text
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                currentSessionTitle = String(clean.prefix(42))
            } else if let firstAtt = firstUser.attachments.first {
                currentSessionTitle = "Phân tích \(firstAtt.fileName)"
            }
        }

        let session = PersistedChatSession(
            id: currentSessionID,
            title: currentSessionTitle,
            updatedAt: Date(),
            messages: finishedMessages.map { $0.toPersisted() }
        )
        ChatHistoryStorage.save(session)

        let preview = finishedMessages.last?.text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let summary = ChatSessionSummary(
            id: session.id,
            title: session.title,
            updatedAt: session.updatedAt,
            messageCount: session.messages.count,
            preview: String(preview.prefix(80))
        )
        sessionSummaries.removeAll { $0.id == session.id }
        sessionSummaries.insert(summary, at: 0)
    }

    // MARK: - Attachments Import
    private struct SlotReservation {
        let accepted: Int
        let wasTrimmed: Bool
    }

    private func reserveAttachmentSlots(requested: Int) -> SlotReservation {
        let free = max(0, Self.maxPendingAttachments - pendingAttachments.count - queuedAttachmentSlots)
        let accepted = min(requested, free)
        let trimmed = accepted < requested
        if trimmed {
            Haptics.light()
            workspace.showToast("Tối đa \(Self.maxPendingAttachments) tệp mỗi lần gửi", isError: true)
        }
        queuedAttachmentSlots += accepted
        return SlotReservation(accepted: accepted, wasTrimmed: trimmed)
    }

    private func beginImportJob(status: String) -> Int {
        activeImportJobs += 1
        isProcessingAttachments = true
        if attachmentStatus.isEmpty {
            attachmentProgress = 0.05
            attachmentStatus = status
        }
        return importGeneration
    }

    private func startImportJobUI(generation: Int, status: String) {
        guard generation == importGeneration else { return }
        isProcessingAttachments = true
        attachmentProgress = 0.05
        attachmentStatus = status
    }

    private func setImportProgress(_ value: Double, _ note: String, generation: Int) {
        guard isProcessingAttachments, generation == importGeneration else { return }
        attachmentProgress = min(max(value, 0), 1)
        attachmentStatus = note
    }

    private func settleImportedFile(_ attachment: ChatAttachment?, generation: Int) -> Bool {
        let isCurrent = generation == importGeneration
        if isCurrent {
            queuedAttachmentSlots = max(0, queuedAttachmentSlots - 1)
        }
        guard let attachment else { return false }
        guard isCurrent, pendingAttachments.count < Self.maxPendingAttachments else {
            try? FileManager.default.removeItem(at: attachment.localURL)
            return false
        }
        pendingAttachments.append(attachment)
        return true
    }

    private func finishImportJob(
        generation: Int,
        unsettled: Int,
        added: Int,
        wasTrimmed: Bool,
        noun: String,
        lastError: String?
    ) {
        let isCurrent = generation == importGeneration
        if isCurrent {
            queuedAttachmentSlots = max(0, queuedAttachmentSlots - unsettled)
        }

        activeImportJobs = max(0, activeImportJobs - 1)
        if activeImportJobs == 0 {
            isProcessingAttachments = false
            attachmentProgress = 0
            attachmentStatus = ""
        }

        guard isCurrent else { return }
        if let lastError {
            Haptics.error()
            workspace.alertMessage = lastError
        } else if added > 0 {
            Haptics.light()
            let base = "Đã đính kèm \(added) \(noun)"
            workspace.showToast(wasTrimmed ? "\(base) • Tối đa \(Self.maxPendingAttachments) tệp" : base)
        }
    }

    func importFromClipboard() {
        let pb = UIPasteboard.general
        if let img = pb.image {
            importDroppedImage(img, suggestedName: "Clipboard_\(Int(Date().timeIntervalSince1970) % 10000).jpg")
            return
        }
        if let str = pb.string?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty {
            if str.count < 240 && !str.contains("\n") {
                draftText = draftText.isEmpty ? str : "\(draftText) \(str)"
                Haptics.light()
                workspace.showToast("Đã dán vào ô chat")
                return
            }
            let reservation = reserveAttachmentSlots(requested: 1)
            guard reservation.accepted > 0 else { return }
            let generation = beginImportJob(status: "Đang tạo tệp từ Clipboard...")
            let previous = attachmentTask
            let suggestedExt = (str.hasPrefix("{") || str.hasPrefix("[")) ? "json"
                : (str.contains("<?xml") || str.contains("<plist")) ? "plist" : "txt"
            let fileName = "Clipboard_\(Int(Date().timeIntervalSince1970) % 10000).\(suggestedExt)"

            attachmentTask = Task { [weak self] in
                await previous?.value
                guard let self else { return }
                self.startImportJobUI(generation: generation, status: "Đang đóng gói văn bản Clipboard...")
                var added = 0
                var lastErr: String?
                do {
                    let att = try await AttachmentProcessor.processPastedText(str, suggestedName: fileName)
                    if self.settleImportedFile(att, generation: generation) { added = 1 }
                } catch {
                    _ = self.settleImportedFile(nil, generation: generation)
                    lastErr = error.localizedDescription
                }
                self.finishImportJob(
                    generation: generation,
                    unsettled: 0,
                    added: added,
                    wasTrimmed: false,
                    noun: "tệp từ Clipboard",
                    lastError: lastErr
                )
            }
            return
        }
        workspace.showToast("Clipboard đang trống", isError: true)
    }

    func importAttachments(from urls: [URL]) {
        guard !urls.isEmpty else { return }
        let reservation = reserveAttachmentSlots(requested: urls.count)
        guard reservation.accepted > 0 else { return }

        let batch = Array(urls.prefix(reservation.accepted))
        let wasTrimmed = reservation.wasTrimmed
        let statusText = "Đang đọc \(batch.count) tệp..."
        let generation = beginImportJob(status: statusText)
        let previous = attachmentTask

        attachmentTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            self.startImportJobUI(generation: generation, status: statusText)

            var addedCount = 0
            var settledCount = 0
            var lastError: String?

            for (idx, url) in batch.enumerated() {
                if Task.isCancelled || generation != self.importGeneration { break }
                let baseStep = Double(idx) / Double(batch.count)
                let stepSpan = 1.0 / Double(batch.count)

                do {
                    let attachment = try await AttachmentProcessor.process(sourceURL: url) { p, note in
                        Task { @MainActor [weak self] in
                            self?.setImportProgress(baseStep + p * stepSpan, note, generation: generation)
                        }
                    }
                    settledCount += 1
                    if self.settleImportedFile(attachment, generation: generation) {
                        addedCount += 1
                    }
                } catch {
                    settledCount += 1
                    _ = self.settleImportedFile(nil, generation: generation)
                    if !(error is CancellationError) {
                        lastError = error.localizedDescription
                    }
                }
            }

            self.finishImportJob(
                generation: generation,
                unsettled: batch.count - settledCount,
                added: addedCount,
                wasTrimmed: wasTrimmed,
                noun: "tệp",
                lastError: lastError
            )
        }
    }

    func importPhotoPickerItems(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        let reservation = reserveAttachmentSlots(requested: items.count)
        guard reservation.accepted > 0 else { return }

        let batch = Array(items.prefix(reservation.accepted))
        let wasTrimmed = reservation.wasTrimmed
        let statusText = "Đang tải \(batch.count) ảnh..."
        let generation = beginImportJob(status: statusText)
        let previous = attachmentTask

        attachmentTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            self.startImportJobUI(generation: generation, status: statusText)

            var addedCount = 0
            var settledCount = 0
            var lastError: String?

            for (idx, item) in batch.enumerated() {
                if Task.isCancelled || generation != self.importGeneration { break }
                let baseStep = Double(idx) / Double(batch.count)
                let stepSpan = 1.0 / Double(batch.count)
                let label = "\(idx + 1)/\(batch.count)"

                do {
                    self.setImportProgress(baseStep + stepSpan * 0.1, "Đang tải ảnh \(label)...", generation: generation)
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        throw AttachmentError.unreadable(
                            name: "Ảnh \(idx + 1)",
                            reason: "Không tải được dữ liệu ảnh từ thư viện."
                        )
                    }
                    try Task.checkCancellation()

                    self.setImportProgress(baseStep + stepSpan * 0.5, "Đang tối ưu ảnh \(label)...", generation: generation)
                    let attachment = try await AttachmentProcessor.processImageData(
                        data,
                        suggestedName: "Photo_\(idx + 1).jpg"
                    )
                    self.setImportProgress(baseStep + stepSpan, "Hoàn tất ảnh \(label)", generation: generation)

                    settledCount += 1
                    if self.settleImportedFile(attachment, generation: generation) {
                        addedCount += 1
                    }
                } catch {
                    settledCount += 1
                    _ = self.settleImportedFile(nil, generation: generation)
                    if !(error is CancellationError) {
                        lastError = error.localizedDescription
                    }
                }
            }

            self.finishImportJob(
                generation: generation,
                unsettled: batch.count - settledCount,
                added: addedCount,
                wasTrimmed: wasTrimmed,
                noun: "ảnh",
                lastError: lastError
            )
        }
    }

    func importDroppedImage(_ image: UIImage, suggestedName: String = "DroppedImage.jpg") {
        let reservation = reserveAttachmentSlots(requested: 1)
        guard reservation.accepted > 0 else { return }

        let statusText = "Đang xử lý ảnh..."
        let generation = beginImportJob(status: statusText)
        let previous = attachmentTask

        attachmentTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            self.startImportJobUI(generation: generation, status: statusText)

            var added = 0
            var lastError: String?
            do {
                let att = try await AttachmentProcessor.processImage(image, suggestedName: suggestedName)
                if self.settleImportedFile(att, generation: generation) { added = 1 }
            } catch {
                _ = self.settleImportedFile(nil, generation: generation)
                if !(error is CancellationError) {
                    lastError = error.localizedDescription
                }
            }

            self.finishImportJob(
                generation: generation,
                unsettled: 0,
                added: added,
                wasTrimmed: false,
                noun: "ảnh",
                lastError: lastError
            )
        }
    }

    func removePendingAttachment(id: UUID) {
        pendingAttachments.removeAll { $0.id == id }
        Haptics.light()
    }

    func clearPendingAttachments() {
        guard !pendingAttachments.isEmpty || isProcessingAttachments else { return }
        importGeneration += 1
        queuedAttachmentSlots = 0
        attachmentTask?.cancel()
        isProcessingAttachments = false
        attachmentProgress = 0
        attachmentStatus = ""
        pendingAttachments.removeAll()
        Haptics.light()
    }

    func openQuickLook(url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            workspace.showToast("Tệp tạm đã được dọn dẹp", isError: true)
            return
        }
        previewQuickLookItem = QuickLookItem(url: url)
    }

    func editUserMessage(id: UUID) {
        guard let idx = messages.firstIndex(where: { $0.id == id && $0.isUser }) else { return }
        stopAI(silent: true)
        let target = messages[idx]
        draftText = target.text
        pendingAttachments = target.attachments
        messages.removeSubrange(idx..<messages.count)
        Haptics.light()
    }

    func regenerateResponse(forAssistantMessageID id: UUID) {
        guard let idx = messages.firstIndex(where: { $0.id == id && !$0.isUser }) else { return }
        guard let prevUserIdx = messages[..<idx].lastIndex(where: { $0.isUser }) else { return }
        let userMsg = messages[prevUserIdx]
        stopAI(silent: true)
        messages.removeSubrange(idx..<messages.count)
        Haptics.light()
        sendMessage(userMsg.text, overrideAttachments: userMsg.attachments, appendUserBubble: false)
    }

    func sendMessage(_ prompt: String, overrideAttachments: [ChatAttachment]? = nil, appendUserBubble: Bool = true) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeAttachments = overrideAttachments ?? pendingAttachments
        guard !trimmed.isEmpty || !activeAttachments.isEmpty else { return }

        stopAI(silent: true)

        if overrideAttachments == nil {
            pendingAttachments = []
        }

        if appendUserBubble {
            messages.append(AIMessage(
                isUser: true,
                text: trimmed.isEmpty ? "Hãy phân tích các tệp đính kèm này." : trimmed,
                attachments: activeAttachments
            ))
        }

        let effectivePrompt = trimmed.isEmpty ? "Hãy phân tích các tệp đính kèm này." : trimmed

        let provider = config.selectedProvider
        let activeModel = config.activeModel
        let key = config.currentAPIKey
        let mode = config.geminiEndpointMode
        let endpoint = config.customEndpoint
        let depth = config.contextDepth
        let streaming = config.useStreaming
        let customInstruction = config.customSystemInstruction

        let summarySnapshot = workspace.summary
        let pinnedSnapshot = workspace.pinnedFilesForAI
        let urlsSnapshot = workspace.scannedBinaryURLs
        let includeURLs = workspace.includeBinaryURLsInAI
        let includeEnt = workspace.includeEntitlementsInAI

        let historySnapshots: [(isUser: Bool, text: String, attachments: [ChatAttachment])] = messages
            .filter { $0.failedPrompt == nil }
            .suffix(10)
            .map { ($0.isUser, $0.text, $0.attachments) }

        let replyMsg = AIMessage(
            isUser: false,
            text: "",
            modelBadge: "\(provider.rawValue) • \(activeModel) • \(depth.rawValue)",
            statusNote: nil,
            isStreaming: true,
            waitingSeconds: 0
        )
        messages.append(replyMsg)
        isAIThinking = true
        Haptics.light()

        waitTimerTask?.cancel()
        waitTimerTask = Task { [weak replyMsg] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let msg = replyMsg, msg.isStreaming, msg.text.isEmpty else { break }
                msg.waitingSeconds += 1
            }
        }

        aiStreamTask = Task { [weak self, weak replyMsg] in
            guard let self, let replyMsg else { return }
            do {
                let (sysPrompt, turns) = await Task.detached(priority: .userInitiated) {
                    let promptStr = IPAWorkspaceStore.buildSystemPrompt(
                        summary: summarySnapshot,
                        depth: depth,
                        pinnedFiles: pinnedSnapshot,
                        scannedBinaryURLs: urlsSnapshot,
                        includeBinaryURLs: includeURLs,
                        includeEntitlements: includeEnt,
                        customInstruction: customInstruction
                    )
                    let builtTurns: [AIChatTurn] = historySnapshots.map { item in
                        var fullText = item.text
                        var imagePayloads: [AIImagePayload] = []

                        for att in item.attachments {
                            if let imgData = att.imageJPEGData {
                                imagePayloads.append(AIImagePayload(
                                    mimeType: "image/jpeg",
                                    base64: imgData.base64EncodedString()
                                ))
                            }
                            if let extracted = att.extractedText, !extracted.isEmpty {
                                fullText += "\n\n[Tệp đính kèm: \(att.fileName) — \(att.summaryNote)]\n\(extracted)"
                            } else if att.kind != .image {
                                fullText += "\n\n[Tệp đính kèm: \(att.fileName) — \(att.summaryNote)]"
                            }
                        }
                        return AIChatTurn(isUser: item.isUser, text: fullText, images: imagePayloads)
                    }
                    return (promptStr, builtTurns)
                }.value

                try Task.checkCancellation()

                let fullReply = try await AIClient.send(
                    provider: provider,
                    model: activeModel,
                    apiKey: key,
                    geminiMode: mode,
                    customEndpoint: endpoint,
                    depth: depth,
                    useStreaming: streaming,
                    systemPrompt: sysPrompt,
                    history: turns,
                    onRetryStatus: { attempt, maxRetries in
                        await MainActor.run {
                            replyMsg.statusNote = "Mạng/máy chủ bận — đang thử lại (\(attempt)/\(maxRetries))..."
                        }
                    },
                    onBatchChunk: { batch in
                        await MainActor.run {
                            replyMsg.statusNote = nil
                            replyMsg.text += batch
                            self.streamScrollTick &+= 1
                        }
                    }
                )

                self.waitTimerTask?.cancel()
                replyMsg.isStreaming = false
                replyMsg.statusNote = nil
                let finalRaw = fullReply.isEmpty ? replyMsg.text : fullReply
                let parsed = await Task.detached(priority: .userInitiated) {
                    AIPatchEngine.extractPatch(from: finalRaw)
                }.value

                replyMsg.text = parsed.cleanText.isEmpty ? (parsed.patch?.summary ?? "Đã hoàn tất.") : parsed.cleanText
                replyMsg.patch = parsed.patch
                self.isAIThinking = false
                self.streamScrollTick &+= 1
                self.persistCurrentSession()
                Haptics.light()
            } catch {
                self.waitTimerTask?.cancel()
                replyMsg.isStreaming = false
                replyMsg.statusNote = nil
                if Task.isCancelled || error is CancellationError {
                    if replyMsg.text.isEmpty {
                        replyMsg.text = "Đã dừng."
                    }
                    self.persistCurrentSession()
                } else {
                    replyMsg.text = "❌ \(error.localizedDescription)"
                    replyMsg.failedPrompt = effectivePrompt
                    replyMsg.failedAttachments = activeAttachments
                    Haptics.error()
                }
                self.isAIThinking = false
            }
        }
    }

    func retryFailedMessage(id: UUID) {
        guard let idx = messages.firstIndex(where: { $0.id == id }),
              let prompt = messages[idx].failedPrompt else { return }
        let atts = messages[idx].failedAttachments
        messages.remove(at: idx)
        Haptics.light()
        sendMessage(prompt, overrideAttachments: atts, appendUserBubble: false)
    }

    func stopAI(silent: Bool = false) {
        aiStreamTask?.cancel()
        aiStreamTask = nil
        waitTimerTask?.cancel()
        waitTimerTask = nil
        if isAIThinking {
            isAIThinking = false
            if !silent { Haptics.medium() }
        }
        for msg in messages where msg.isStreaming {
            msg.isStreaming = false
            msg.statusNote = nil
            if msg.text.isEmpty {
                msg.text = "Đã dừng."
            }
        }
    }

    func clearChat() {
        stopAI(silent: true)
        ChatHistoryStorage.deleteSession(id: currentSessionID)
        sessionSummaries.removeAll { $0.id == currentSessionID }
        currentSessionID = UUID()
        currentSessionTitle = "Cuộc trò chuyện mới"
        messages.removeAll()
        pendingAttachments.removeAll()
        draftText = ""
        Haptics.light()
    }

    func applyAIPatch(messageID: UUID) {
        guard let sum = workspace.summary,
              let msg = messages.first(where: { $0.id == messageID }),
              let patch = msg.patch else { return }

        let actions = patch.actions
        let appBundle = sum.appBundleURL
        let wsRoot = sum.workspaceRoot
        let backupDir = workspace.undoBackupDir
        let patchLabel = patch.summary ?? "AI Patch (\(actions.count) bước)"

        Task {
            let (step, logs) = await Task.detached(priority: .userInitiated) {
                let targets = AIPatchEngine.targetURLs(for: actions, appBundleURL: appBundle, workspaceRoot: wsRoot)
                let s = IPAWorkspaceStore.createUndoStep(label: patchLabel, for: targets, rootBackupDir: backupDir)
                let outputLogs = AIPatchEngine.apply(actions: actions, appBundleURL: appBundle, workspaceRoot: wsRoot)
                return (s, outputLogs)
            }.value

            workspace.pushUndoStep(step)
            msg.patchApplied = true
            for l in logs.reversed() { workspace.changeLog.insert(l, at: 0) }
            workspace.refreshWorkspace()
            persistCurrentSession()
            Haptics.success()
            workspace.showToast("Đã áp dụng \(actions.count) thay đổi vào IPA")
        }
    }
}

// MARK: - Universal Drag & Drop Transferable
struct DroppedFileTransfer: Transferable, Sendable {
    let copiedURL: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .item) { received in
            let safeName = received.file.lastPathComponent
            let dest = AttachmentProcessor.cacheDirectory
                .appendingPathComponent("\(UUID().uuidString)_\(safeName)")
            if FileManager.default.fileExists(atPath: dest.path) {
                try? FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: received.file, to: dest)
            return DroppedFileTransfer(copiedURL: dest)
        }
    }
}
// === HẾT PHẦN 3/5 ===
// ============================================================================
// TUEEHUB IPA STUDIO v7.1 — PHẦN 4/5
// Dán nối tiếp ngay sau dòng "// === HẾT PHẦN 3/5 ==="
// ============================================================================

// MARK: - Markdown & Code Block Parser (Hỗ trợ cả khi đang Streaming)
enum MessageContentBlock: Identifiable, Sendable {
    case text(id: Int, content: String)
    case code(id: Int, language: String, content: String)

    var id: Int {
        switch self {
        case .text(let id, _): return id
        case .code(let id, _, _): return id
        }
    }
}

enum MarkdownBlockParser {
    static func parse(_ raw: String) -> [MessageContentBlock] {
        guard raw.contains("```") else {
            return [.text(id: 0, content: raw)]
        }

        let lines = raw.components(separatedBy: "\n")
        var blocks: [MessageContentBlock] = []
        var currentText: [String] = []
        var currentCode: [String] = []
        var currentLang = ""
        var inCode = false
        var nextID = 0

        func flushText() {
            let joined = currentText.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !joined.isEmpty {
                blocks.append(.text(id: nextID, content: joined))
                nextID += 1
            }
            currentText.removeAll(keepingCapacity: true)
        }

        func flushCode() {
            let joined = currentCode.joined(separator: "\n")
            blocks.append(.code(id: nextID, language: currentLang, content: joined))
            nextID += 1
            currentCode.removeAll(keepingCapacity: true)
            currentLang = ""
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCode {
                    flushCode()
                    inCode = false
                } else {
                    flushText()
                    currentLang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    inCode = true
                }
            } else if inCode {
                currentCode.append(line)
            } else {
                currentText.append(line)
            }
        }

        if inCode {
            flushCode()
        } else {
            flushText()
        }

        return blocks.isEmpty ? [.text(id: 0, content: raw)] : blocks
    }
}

// MARK: - Rich Markdown + Copyable Code Block Renderer
private struct RichMessageContentView: View {
    let text: String
    let isUser: Bool
    let onCopyCode: (String) -> Void

    private var blocks: [MessageContentBlock] {
        isUser ? [.text(id: 0, content: text)] : MarkdownBlockParser.parse(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks) { block in
                switch block {
                case .text(_, let content):
                    inlineMarkdownText(content)
                        .font(.subheadline)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)

                case .code(_, let language, let code):
                    CodeBlockCard(
                        language: language,
                        code: code,
                        onCopy: { onCopyCode(code) }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func inlineMarkdownText(_ raw: String) -> some View {
        if !isUser,
           let attributed = try? AttributedString(
               markdown: raw,
               options: AttributedString.MarkdownParsingOptions(
                   interpretedSyntax: .inlineOnlyPreservingWhitespace
               )
           ) {
            Text(attributed)
        } else {
            Text(raw)
        }
    }
}

private struct CodeBlockCard: View {
    let language: String
    let code: String
    let onCopy: () -> Void

    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language.isEmpty ? "CODE" : language.uppercased())
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)

                Spacer(minLength: 8)

                Button {
                    onCopy()
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.4))
                        copied = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                        Text(copied ? "Đã copy" : "Copy")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(copied ? Color.green : Color.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.05))

            Divider().opacity(0.4)

            ScrollView(.horizontal, showsIndicators: true) {
                Text(code)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color(uiColor: .tertiarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.6)
        }
    }
}

// MARK: - Quick Prompt Suggestions
private struct QuickPromptItem: Identifiable {
    let id = UUID()
    let icon: String
    let title: String
    let prompt: String
}

// MARK: - Tab 2: AI Studio v7.1 (Mod Presets + Token Stats + Cert-Gated Direct Install)
struct AIStudioTab: View {
    let workspace: IPAWorkspaceStore
    let config: APIConfigStore
    let chat: AIChatStore
    let certs: CertificateStore

    @State private var showModelPicker = false
    @State private var showHistorySheet = false
    @State private var showPhotoPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var isDropTargeted = false
    @State private var isNearBottom = true
    @Namespace private var glassNamespace

    private var quickPrompts: [QuickPromptItem] {
        if let sum = workspace.summary {
            return [
                QuickPromptItem(
                    icon: "stethoscope",
                    title: "Kiểm tra Sideload",
                    prompt: "Phân tích toàn diện IPA \(sum.displayName) hiện tại: có vấn đề gì khi Sideload bằng Free Apple ID không và đề xuất patch tối ưu."
                ),
                QuickPromptItem(
                    icon: "wand.and.stars",
                    title: "Tối ưu Info.plist",
                    prompt: "Bật UIFileSharingEnabled, gỡ giới hạn UISupportedDevices và xóa thư mục PlugIns/Watch bằng ipa_patch."
                ),
                QuickPromptItem(
                    icon: "doc.on.doc",
                    title: "Nhân bản App",
                    prompt: "Đổi Bundle ID và tên hiển thị của \(sum.displayName) để cài song song với bản gốc (Clone), xuất khối ipa_patch."
                ),
                QuickPromptItem(
                    icon: "shield.lefthalf.filled",
                    title: "Soi Mach-O & Dylib",
                    prompt: "Phân tích kiến trúc Mach-O, trạng thái FairPlay, các dylib đang nhúng và rủi ro bảo mật của ứng dụng này."
                )
            ]
        } else {
            return [
                QuickPromptItem(
                    icon: "doc.text.magnifyingglass",
                    title: "Phân tích tệp / PDF",
                    prompt: "Hãy tóm tắt các điểm quan trọng nhất và trích xuất cấu trúc chính từ tệp tôi sắp đính kèm."
                ),
                QuickPromptItem(
                    icon: "chevron.left.forwardslash.chevron.right",
                    title: "Debug mã nguồn",
                    prompt: "Kiểm tra lỗi logic, tối ưu hiệu năng và giải thích chi tiết đoạn mã nguồn tôi cung cấp."
                ),
                QuickPromptItem(
                    icon: "wrench.and.screwdriver",
                    title: "Hỏi kỹ thuật IPA",
                    prompt: "Hướng dẫn nhanh cách chuẩn bị file .ipa, chứng chỉ .p12/.mobileprovision và inject .dylib an toàn để cài về máy không bị crash."
                )
            ]
        }
    }

    private var hasPinnedContext: Bool {
        workspace.summary != nil && (
            !workspace.pinnedFilesForAI.isEmpty
            || workspace.includeEntitlementsInAI
            || (workspace.includeBinaryURLsInAI && !workspace.scannedBinaryURLs.isEmpty)
        )
    }

    private var sessionTokenLabel: String {
        let tok = chat.totalSessionEstimatedTokens
        if tok >= 1000 {
            return String(format: "~%.1fk tok", Double(tok) / 1000.0)
        }
        return "~\(tok) tok"
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ZStack(alignment: .bottomTrailing) {
                    if chat.messages.isEmpty {
                        emptyStateView
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 14) {
                                ForEach(chat.messages) { msg in
                                    AIMessageBubble(
                                        message: msg,
                                        canApplyPatch: workspace.summary != nil,
                                        hasUsableCertificate: certs.hasUsableCertificate,
                                        activeCertificateName: certs.activeCertificate?.displayName,
                                        isAIThinking: chat.isAIThinking,
                                        onApply: { chat.applyAIPatch(messageID: msg.id) },
                                        onDirectInstall: {
                                            certs.requireCertificateAndExecute(
                                                reason: "Nhập chứng chỉ .p12, tệp .mobileprovision và mật khẩu để cài thẳng ứng dụng đã chỉnh sửa về máy."
                                            ) { cert in
                                                workspace.installEditedApp(
                                                    using: cert,
                                                    embedProvision: certs.embedProvisionOnExport,
                                                    syncFixedBundleID: certs.syncFixedBundleIDOnExport,
                                                    installMethod: certs.installMethod,
                                                    signingServerURL: certs.signingServerURL
                                                )
                                            }
                                        },
                                        onRetry: { chat.retryFailedMessage(id: msg.id) },
                                        onRegenerate: { chat.regenerateResponse(forAssistantMessageID: msg.id) },
                                        onEditUser: { chat.editUserMessage(id: msg.id) },
                                        onCopy: { textToCopy in
                                            UIPasteboard.general.string = textToCopy
                                            Haptics.light()
                                            workspace.showToast("Đã sao chép")
                                        },
                                        onPreviewAttachment: { url in
                                            Haptics.light()
                                            chat.openQuickLook(url: url)
                                        }
                                    )
                                    .id(msg.id)
                                }

                                Color.clear
                                    .frame(height: 6)
                                    .id("chatBottomAnchor")
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                        }
                        .scrollDismissesKeyboard(.interactively)
                        .onScrollGeometryChange(for: Bool.self) { geo in
                            let distanceFromBottom = geo.contentSize.height - (geo.contentOffset.y + geo.containerSize.height)
                            return distanceFromBottom < 90
                        } action: { _, near in
                            if isNearBottom != near {
                                withAnimation(.snappy(duration: 0.2)) {
                                    isNearBottom = near
                                }
                            }
                        }
                        .onChange(of: chat.messages.count) {
                            isNearBottom = true
                            withAnimation(.easeOut(duration: 0.22)) {
                                proxy.scrollTo("chatBottomAnchor", anchor: .bottom)
                            }
                        }
                        .onChange(of: chat.streamScrollTick) {
                            guard isNearBottom else { return }
                            proxy.scrollTo("chatBottomAnchor", anchor: .bottom)
                        }

                        if !isNearBottom {
                            Button {
                                Haptics.light()
                                isNearBottom = true
                                withAnimation(.snappy) {
                                    proxy.scrollTo("chatBottomAnchor", anchor: .bottom)
                                }
                            } label: {
                                Image(systemName: "arrow.down")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.primary)
                                    .frame(width: 34, height: 34)
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.circle)
                            .padding(.trailing, 16)
                            .padding(.bottom, 10)
                            .transition(.scale(scale: 0.7).combined(with: .opacity))
                            .accessibilityLabel("Cuộn xuống tin nhắn mới nhất")
                        }
                    }

                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
                            .padding(12)
                            .overlay {
                                Label("Thả tệp vào đây để đính kèm", systemImage: "arrow.down.doc.fill")
                                    .font(.headline)
                                    .padding(.horizontal, 18)
                                    .padding(.vertical, 12)
                                    .glassEffect(.regular.tint(Color.accentColor.opacity(0.2)), in: .capsule)
                            }
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
                .dropDestination(for: DroppedFileTransfer.self) { items, _ in
                    let urls = items.map(\.copiedURL)
                    guard !urls.isEmpty else { return false }
                    chat.importAttachments(from: urls)
                    return true
                } isTargeted: { targeted in
                    withAnimation(.snappy(duration: 0.2)) {
                        isDropTargeted = targeted
                    }
                }
                .safeAreaInset(edge: .top, spacing: 0) {
                    VStack(spacing: 4) {
                        AIStudioHeaderBar(
                            config: config,
                            glassNamespace: glassNamespace,
                            onOpenModelPicker: {
                                Haptics.light()
                                showModelPicker = true
                            }
                        )

                        if hasPinnedContext {
                            AIPinnedContextBar(workspace: workspace)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                    .animation(.snappy, value: hasPinnedContext)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    AIStudioComposerBar(
                        chat: chat,
                        onPickFiles: { openFilePicker() },
                        onPickPhotos: { openPhotoPicker() },
                        onPasteClipboard: {
                            Haptics.light()
                            chat.importFromClipboard()
                        }
                    )
                }
            }
            .navigationTitle(chat.messages.isEmpty ? "AI Studio" : chat.currentSessionTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Haptics.light()
                        chat.refreshSessionList()
                        showHistorySheet = true
                    } label: {
                        Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                    }
                    .accessibilityLabel("Lịch sử phiên chat")
                }

                if !chat.messages.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            chat.startNewSession()
                        } label: {
                            Image(systemName: "square.and.pencil")
                        }
                        .accessibilityLabel("Phiên chat mới")
                    }
                }

                if workspace.canUndo {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            workspace.performUndo()
                        } label: {
                            Image(systemName: "arrow.uturn.backward")
                        }
                        .accessibilityLabel("Hoàn tác (\(workspace.undoCount))")
                    }
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            Haptics.light()
                            showModelPicker = true
                        } label: {
                            Label("Chọn Model & API Key", systemImage: "slider.horizontal.3")
                        }

                        Button {
                            Haptics.light()
                            certs.openCertificateManager()
                        } label: {
                            Label(
                                certs.hasUsableCertificate
                                    ? "Chứng chỉ: \(certs.activeCertificate?.displayName ?? "Hợp lệ")"
                                    : "Nhập chứng chỉ (.p12 & .mobi)",
                                systemImage: certs.hasUsableCertificate ? "checkmark.seal.fill" : "signature"
                            )
                        }

                        if workspace.summary != nil {
                            Menu {
                                ForEach(AIModPreset.defaults) { preset in
                                    Button {
                                        Haptics.light()
                                        chat.sendMessage(preset.prompt)
                                    } label: {
                                        Label(preset.title, systemImage: preset.icon)
                                    }
                                }
                            } label: {
                                Label("Mẫu lệnh Mod IPA nhanh", systemImage: "wand.and.stars")
                            }
                        }

                        if !chat.messages.isEmpty {
                            Divider()

                            Text("Phiên này: \(chat.messages.count) tin • \(sessionTokenLabel)")

                            Button {
                                chat.exportCurrentSessionMarkdown()
                            } label: {
                                Label("Xuất hội thoại (.md)", systemImage: "square.and.arrow.up")
                            }

                            Button(role: .destructive) {
                                chat.clearChat()
                            } label: {
                                Label("Xóa phiên hiện tại", systemImage: "trash")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Tùy chọn AI Studio")
                }
            }
            .photosPicker(
                isPresented: $showPhotoPicker,
                selection: $selectedPhotoItems,
                maxSelectionCount: AIChatStore.maxPendingAttachments,
                matching: .images
            )
            .onChange(of: selectedPhotoItems) { _, newItems in
                guard !newItems.isEmpty else { return }
                chat.importPhotoPickerItems(newItems)
                selectedPhotoItems = []
            }
            .sheet(isPresented: $showModelPicker) {
                AIModelSelectorSheet(config: config)
            }
            .sheet(isPresented: $showHistorySheet) {
                ChatHistorySheet(chat: chat)
            }
            .sheet(item: Bindable(chat).previewQuickLookItem) { item in
                QuickLookPreviewSheet(url: item.url)
                    .ignoresSafeArea()
            }
        }
    }

    private var emptyStateView: some View {
        ScrollView {
            VStack(spacing: 20) {
                Spacer(minLength: 28)

                VStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 40, weight: .semibold))
                        .foregroundStyle(.tint)
                        .symbolEffect(.pulse.byLayer)

                    Text("AI Studio v7.1")
                        .font(.title2.weight(.bold))

                    Text(
                        workspace.summary == nil
                        ? "Đính kèm ảnh, PDF, mã nguồn, DOCX, XLSX, PPTX, ZIP hoặc dán trực tiếp từ Clipboard."
                        : "Đang gắn với \(workspace.summary?.displayName ?? "IPA"). AI tạo gói patch áp dụng 1 chạm và cài thẳng ứng dụng về máy với chứng chỉ .p12."
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                }

                VStack(alignment: .leading, spacing: 8) {
                    ForEach(quickPrompts) { item in
                        Button {
                            Haptics.light()
                            chat.sendMessage(item.prompt)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: item.icon)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.tint)
                                    .frame(width: 28)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(item.prompt)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "arrow.up.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)

                HStack(spacing: 10) {
                    Button {
                        openFilePicker()
                    } label: {
                        Label("Đính kèm tệp", systemImage: "paperclip")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)

                    Button {
                        Haptics.light()
                        chat.importFromClipboard()
                    } label: {
                        Label("Dán Clipboard", systemImage: "doc.on.clipboard")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                }

                Spacer(minLength: 24)
            }
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func openFilePicker() {
        Haptics.light()
        NativeFilePicker.dismissKeyboard()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            NativeFilePicker.shared.pick(allowsMultiple: true, types: [.item]) { urls in
                guard !urls.isEmpty else { return }
                chat.importAttachments(from: urls)
            }
        }
    }

    private func openPhotoPicker() {
        Haptics.light()
        NativeFilePicker.dismissKeyboard()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            showPhotoPicker = true
        }
    }
}

// MARK: - Pinned IPA Context Strip
private struct AIPinnedContextBar: View {
    let workspace: IPAWorkspaceStore

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if workspace.includeEntitlementsInAI {
                    contextChip(icon: "lock.shield", title: "Entitlements", tint: Color.orange) {
                        workspace.includeEntitlementsInAI = false
                        Haptics.light()
                    }
                }

                if workspace.includeBinaryURLsInAI && !workspace.scannedBinaryURLs.isEmpty {
                    contextChip(icon: "link", title: "\(workspace.scannedBinaryURLs.count) URL Binary", tint: Color.blue) {
                        workspace.includeBinaryURLsInAI = false
                        Haptics.light()
                    }
                }

                ForEach(workspace.pinnedFilesForAI, id: \.self) { relPath in
                    contextChip(
                        icon: "sparkles",
                        title: (relPath as NSString).lastPathComponent,
                        tint: Color.purple
                    ) {
                        workspace.togglePinForAI(relPath)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 3)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func contextChip(icon: String, title: String, tint: Color, onRemove: @escaping () -> Void) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(tint)
            Text(title)
                .font(.caption2.weight(.medium))
                .lineLimit(1)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .padding(2)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .glassEffect(.regular, in: .capsule)
    }
}

// MARK: - Top Header Bar
private struct AIStudioHeaderBar: View {
    let config: APIConfigStore
    let glassNamespace: Namespace.ID
    let onOpenModelPicker: () -> Void

    private var indicatorColor: Color {
        switch config.validationState(for: config.selectedProvider) {
        case .empty: return Color.orange
        case .scanning: return Color.blue
        case .valid: return Color.green
        case .invalid: return Color.red
        }
    }

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button(action: onOpenModelPicker) {
                    HStack(spacing: 6) {
                        if case .scanning = config.validationState(for: config.selectedProvider) {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Circle()
                                .fill(indicatorColor)
                                .frame(width: 8, height: 8)
                        }
                        Text(config.activeModel)
                            .font(.caption.weight(.semibold).monospaced())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .contentTransition(.numericText())
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .capsule)
                .glassEffectID("modelPicker", in: glassNamespace)

                Spacer(minLength: 4)

                HStack(spacing: 2) {
                    ForEach(AIContextDepth.allCases) { depth in
                        let isSelected = config.contextDepth == depth
                        Button {
                            withAnimation(.snappy(duration: 0.26, extraBounce: 0.08)) {
                                config.switchDepth(depth)
                            }
                        } label: {
                            Text(depth.rawValue)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background {
                                    if isSelected {
                                        Capsule()
                                            .fill(Color.accentColor.opacity(0.24))
                                            .matchedGeometryEffect(id: "depthActivePill", in: glassNamespace)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .glassEffect(.regular.interactive(), in: .capsule)
                .glassEffectID("depthSwitcher", in: glassNamespace)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }
}

// MARK: - Unified Expanding Glass Composer
private struct AIStudioComposerBar: View {
    @Bindable var chat: AIChatStore
    let onPickFiles: () -> Void
    let onPickPhotos: () -> Void
    let onPasteClipboard: () -> Void

    private let composerShape = RoundedRectangle(cornerRadius: 26, style: .continuous)

    private var hasAttachmentsOrProgress: Bool {
        !chat.pendingAttachments.isEmpty || chat.isProcessingAttachments
    }

    private var canSend: Bool {
        !chat.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !chat.pendingAttachments.isEmpty
    }

    private var tokenHintText: String {
        let tok = chat.pendingEstimatedTokens
        if tok >= 1000 {
            return String(format: "~%.1fk tok", Double(tok) / 1000.0)
        }
        return "~\(tok) tok"
    }

    private var attachmentStripHeight: CGFloat {
        chat.pendingAttachments.contains(where: { $0.kind == .image }) ? 68 : 58
    }

    var body: some View {
        VStack(spacing: 0) {
            if hasAttachmentsOrProgress {
                VStack(spacing: 8) {
                    if chat.isProcessingAttachments {
                        HStack(spacing: 10) {
                            ProgressView(value: min(max(chat.attachmentProgress, 0), 1))
                                .progressViewStyle(.linear)
                                .frame(width: 78)
                                .animation(.easeOut(duration: 0.2), value: chat.attachmentProgress)
                            Text(chat.attachmentStatus)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 10)
                        .padding(.bottom, chat.pendingAttachments.isEmpty ? 10 : 0)
                    }

                    if !chat.pendingAttachments.isEmpty {
                        VStack(spacing: 6) {
                            HStack(spacing: 8) {
                                Label(
                                    "\(chat.pendingAttachments.count)/\(AIChatStore.maxPendingAttachments) tệp • \(tokenHintText)",
                                    systemImage: "paperclip"
                                )
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .contentTransition(.numericText())

                                Spacer(minLength: 8)

                                Button {
                                    withAnimation(.snappy(duration: 0.25)) {
                                        chat.clearPendingAttachments()
                                    }
                                } label: {
                                    Text("Xóa hết")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Color.red.opacity(0.85))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Xóa hết tệp đính kèm")
                            }
                            .padding(.horizontal, 14)

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(alignment: .center, spacing: 8) {
                                    ForEach(chat.pendingAttachments) { item in
                                        ComposerAttachmentTile(
                                            attachment: item,
                                            onTap: {
                                                Haptics.light()
                                                chat.openQuickLook(url: item.localURL)
                                            },
                                            onRemove: {
                                                withAnimation(.snappy(duration: 0.24)) {
                                                    chat.removePendingAttachment(id: item.id)
                                                }
                                            }
                                        )
                                        .transition(.scale(scale: 0.86).combined(with: .opacity))
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 2)
                            }
                            .frame(height: attachmentStripHeight)
                        }
                        .padding(.top, chat.isProcessingAttachments ? 2 : 10)
                        .padding(.bottom, 8)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))

                Divider()
                    .opacity(0.35)
                    .padding(.horizontal, 12)
            }

            HStack(alignment: .bottom, spacing: 8) {
                Menu {
                    Button {
                        onPickFiles()
                    } label: {
                        Label("Chọn nhiều tệp", systemImage: "doc.badge.plus")
                    }

                    Button {
                        onPickPhotos()
                    } label: {
                        Label("Chọn nhiều ảnh", systemImage: "photo.on.rectangle.angled")
                    }

                    Divider()

                    Button {
                        onPasteClipboard()
                    } label: {
                        Label("Dán ảnh / text từ Clipboard", systemImage: "doc.on.clipboard")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 34, height: 34)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                .accessibilityLabel("Đính kèm tệp, ảnh hoặc dán Clipboard")

                TextField(
                    chat.pendingAttachments.isEmpty ? "Nhập yêu cầu..." : "Hỏi về \(chat.pendingAttachments.count) tệp đã đính kèm...",
                    text: $chat.draftText,
                    axis: .vertical
                )
                .font(.subheadline)
                .lineLimit(1...5)
                .padding(.vertical, 7)
                .frame(minHeight: 34, alignment: .center)

                if chat.isAIThinking {
                    Button {
                        withAnimation(.snappy) {
                            chat.stopAI()
                        }
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(Color.red, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dừng phản hồi AI")
                } else {
                    Button {
                        let text = chat.draftText
                        chat.draftText = ""
                        withAnimation(.snappy) {
                            chat.sendMessage(text)
                        }
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(
                                (canSend && !chat.isProcessingAttachments)
                                    ? Color.accentColor
                                    : Color.secondary.opacity(0.35),
                                in: Circle()
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend || chat.isProcessingAttachments)
                    .accessibilityLabel("Gửi yêu cầu")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .clipShape(composerShape)
        .glassEffect(.regular.interactive(), in: composerShape)
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .animation(.snappy(duration: 0.28, extraBounce: 0.04), value: hasAttachmentsOrProgress)
        .animation(.snappy(duration: 0.24), value: chat.pendingAttachments.map(\.id))
    }
}

// MARK: - Thẻ đính kèm bên trong ô chat
private struct ComposerAttachmentTile: View {
    let attachment: ChatAttachment
    let onTap: () -> Void
    let onRemove: () -> Void

    private let tileRadius: CGFloat = 14

    var body: some View {
        if attachment.kind == .image {
            ZStack(alignment: .topTrailing) {
                Button(action: onTap) {
                    ZStack(alignment: .bottomLeading) {
                        if let data = attachment.imageThumbnailData, let uiImage = UIImage(data: data) {
                            Image(uiImage: uiImage)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 64, height: 64)
                                .clipped()
                        } else {
                            ZStack {
                                attachment.tintColor.opacity(0.18)
                                Image(systemName: attachment.systemImage)
                                    .font(.title3)
                                    .foregroundStyle(attachment.tintColor)
                            }
                            .frame(width: 64, height: 64)
                        }

                        Text(attachment.formattedSize)
                            .font(.system(size: 8.5, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.55), in: Capsule())
                            .padding(4)
                    }
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: tileRadius, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: tileRadius, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.6)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Xem ảnh \(attachment.fileName)")

                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 20, height: 20)
                        .background(Color.black.opacity(0.62), in: Circle())
                        .padding(3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Gỡ ảnh \(attachment.fileName)")
            }
            .frame(width: 64, height: 64)
        } else {
            HStack(spacing: 8) {
                Button(action: onTap) {
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(attachment.tintColor.opacity(0.16))
                            .frame(width: 36, height: 36)
                            .overlay {
                                VStack(spacing: 1) {
                                    Image(systemName: attachment.systemImage)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(attachment.tintColor)
                                    Text(attachment.badgeText)
                                        .font(.system(size: 7.5, weight: .heavy, design: .rounded))
                                        .foregroundStyle(attachment.tintColor)
                                        .lineLimit(1)
                                }
                            }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(attachment.fileName)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("\(attachment.formattedSize) • \(attachment.shortNote)")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Xem tệp \(attachment.fileName)")

                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Gỡ tệp \(attachment.fileName)")
            }
            .padding(.leading, 8)
            .padding(.trailing, 8)
            .frame(height: 54)
            .frame(maxWidth: 210)
            .background(Color(uiColor: .secondarySystemGroupedBackground).opacity(0.85), in: RoundedRectangle(cornerRadius: tileRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: tileRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.6)
            }
        }
    }
}

// MARK: - Attachment Strip trong bong bóng tin nhắn
private struct AttachmentBubbleStrip: View {
    let attachments: [ChatAttachment]
    let onPreview: (URL) -> Void

    private var row: some View {
        HStack(spacing: 8) {
            ForEach(attachments) { att in
                BubbleAttachmentCard(attachment: att, onTap: { onPreview(att.localURL) })
            }
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row
            ScrollView(.horizontal, showsIndicators: false) {
                row
            }
            .frame(height: attachments.contains(where: { $0.kind == .image }) ? 76 : 54)
        }
    }
}

private struct BubbleAttachmentCard: View {
    let attachment: ChatAttachment
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            if attachment.kind == .image {
                ZStack(alignment: .bottomLeading) {
                    if let data = attachment.imageThumbnailData, let uiImage = UIImage(data: data) {
                        Image(uiImage: uiImage)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 74, height: 74)
                            .clipped()
                    } else {
                        ZStack {
                            attachment.tintColor.opacity(0.16)
                            Image(systemName: attachment.systemImage)
                                .font(.title3)
                                .foregroundStyle(attachment.tintColor)
                        }
                        .frame(width: 74, height: 74)
                    }

                    Text(attachment.formattedSize)
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.black.opacity(0.55), in: Capsule())
                        .padding(4)
                }
                .frame(width: 74, height: 74)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.6)
                }
            } else {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(attachment.tintColor.opacity(0.16))
                        .frame(width: 34, height: 34)
                        .overlay {
                            VStack(spacing: 1) {
                                Image(systemName: attachment.systemImage)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(attachment.tintColor)
                                Text(attachment.badgeText)
                                    .font(.system(size: 7.5, weight: .heavy, design: .rounded))
                                    .foregroundStyle(attachment.tintColor)
                            }
                        }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(attachment.fileName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("\(attachment.formattedSize) • \(attachment.shortNote)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 52)
                .frame(maxWidth: 184, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.6)
                }
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Message Bubble v7.1 (Thẻ Patch: Nút Áp dụng + Nút Xanh Dương "Cài đặt thẳng về máy")
struct AIMessageBubble: View {
    let message: AIMessage
    let canApplyPatch: Bool
    let hasUsableCertificate: Bool
    let activeCertificateName: String?
    let isAIThinking: Bool
    let onApply: () -> Void
    let onDirectInstall: () -> Void
    let onRetry: () -> Void
    let onRegenerate: () -> Void
    let onEditUser: () -> Void
    let onCopy: (String) -> Void
    let onPreviewAttachment: (URL) -> Void

    private let bubbleShape = RoundedRectangle(cornerRadius: 20, style: .continuous)
    private let patchShape = RoundedRectangle(cornerRadius: 20, style: .continuous)

    var body: some View {
        VStack(alignment: message.isUser ? .trailing : .leading, spacing: 8) {
            if let badge = message.modelBadge {
                HStack(spacing: 6) {
                    Text(badge)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    if message.isStreaming {
                        ProgressView().controlSize(.mini)
                    }
                }
            }

            if !message.attachments.isEmpty {
                AttachmentBubbleStrip(
                    attachments: message.attachments,
                    onPreview: onPreviewAttachment
                )
            }

            Group {
                if message.text.isEmpty && message.isStreaming {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        if let note = message.statusNote {
                            Text(note)
                                .font(.subheadline)
                                .foregroundStyle(Color.orange)
                        } else {
                            Text(message.waitingSeconds > 0 ? "Đang kết nối... (\(message.waitingSeconds)s)" : "Đang kết nối...")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    RichMessageContentView(
                        text: message.text,
                        isUser: message.isUser,
                        onCopyCode: onCopy
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(
                message.isUser
                    ? AnyShapeStyle(Color.accentColor)
                    : AnyShapeStyle(Color(uiColor: .secondarySystemGroupedBackground)),
                in: bubbleShape
            )
            .foregroundStyle(message.isUser ? Color.white : Color.primary)
            .contextMenu {
                Button {
                    onCopy(message.text)
                } label: {
                    Label("Sao chép nội dung", systemImage: "doc.on.doc")
                }

                if message.isUser && !isAIThinking {
                    Button(action: onEditUser) {
                        Label("Sửa & gửi lại", systemImage: "pencil")
                    }
                }

                if !message.isUser && !message.isStreaming && message.failedPrompt == nil && !isAIThinking {
                    Button(action: onRegenerate) {
                        Label("Tạo lại câu trả lời", systemImage: "arrow.clockwise")
                    }
                }
            }

            if !message.isUser && !message.isStreaming && message.failedPrompt == nil && !message.text.isEmpty {
                HStack(spacing: 14) {
                    Button {
                        onCopy(message.text)
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)

                    if !isAIThinking {
                        Button(action: onRegenerate) {
                            Label("Tạo lại", systemImage: "arrow.clockwise")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 4)
            }

            if message.failedPrompt != nil {
                HStack(spacing: 8) {
                    Button(action: onRetry) {
                        Label("Thử lại", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)

                    Button {
                        onCopy(message.text)
                    } label: {
                        Label("Copy lỗi", systemImage: "doc.on.doc")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
            }

            // MARK: - Thẻ AI Patch v7.1 (Áp dụng vào IPA + Nút Xanh Dương Cài đặt thẳng về máy)
            if let patch = message.patch {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "wand.and.stars")
                            .foregroundStyle(Color.green)
                        Text(patch.summary ?? "Gói chỉnh sửa AI (\(patch.actions.count) bước)")
                            .font(.subheadline.weight(.semibold))
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(patch.actions) { act in
                            HStack(alignment: .top, spacing: 6) {
                                Text("•").foregroundStyle(.tint)
                                Text(act.displayTitle)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    VStack(spacing: 8) {
                        // Nút 1: Áp dụng ngay vào IPA
                        Button(action: onApply) {
                            Label(
                                message.patchApplied ? "Đã áp dụng vào IPA" : "Áp dụng ngay vào IPA",
                                systemImage: message.patchApplied ? "checkmark.circle.fill" : "bolt.fill"
                            )
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                        .tint(message.patchApplied ? Color.green : Color.indigo)
                        .disabled(!canApplyPatch || message.patchApplied)

                        // Nút 2 (v7.1): Nút XANH DƯƠNG "Tải xuống & Cài về máy" — bắt nhập .p12 + .mobileprovision + mật khẩu
                        Button(action: onDirectInstall) {
                            HStack(spacing: 6) {
                                Image(systemName: hasUsableCertificate ? "arrow.down.app.fill" : "lock.shield.fill")
                                    .font(.subheadline.weight(.semibold))
                                Text(hasUsableCertificate ? "Tải xuống & Cài về máy" : "Tải xuống & Cài về máy (Cần chứng chỉ)")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                        .tint(Color.blue)
                        .disabled(!canApplyPatch)

                        if hasUsableCertificate, let certName = activeCertificateName {
                            HStack(spacing: 4) {
                                Image(systemName: "checkmark.seal.fill")
                                    .font(.caption2)
                                    .foregroundStyle(Color.green)
                                Text("Đang dùng chứng chỉ: \(certName)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .center)
                        } else {
                            HStack(spacing: 4) {
                                Image(systemName: "key.fill")
                                    .font(.caption2)
                                    .foregroundStyle(Color.blue)
                                Text("Yêu cầu .p12 + .mobileprovision + mật khẩu để cài về máy")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .center)
                        }
                    }
                }
                .padding(14)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: patchShape)
                .overlay {
                    patchShape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: message.isUser ? .trailing : .leading)
    }
}

// MARK: - v7.1: Cổng Nhập Chứng chỉ (.p12 + .mobileprovision + Mật khẩu) & Cấu hình Cài Thẳng
struct CertificateGateSheet: View {
    let certs: CertificateStore
    @Environment(\.dismiss) private var dismiss

    @State private var pickedP12URL: URL?
    @State private var pickedProvisionURL: URL?
    @State private var p12Password: String = ""
    @State private var showPassword: Bool = false
    @State private var customCertName: String = ""

    private var canSubmitImport: Bool {
        pickedP12URL != nil
            && pickedProvisionURL != nil
            && !p12Password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !certs.isValidatingImport
    }

    var body: some View {
        NavigationStack {
            Form {
                if let reason = certs.gateReasonText {
                    Section {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "lock.shield.fill")
                                .font(.title2)
                                .foregroundStyle(Color.blue)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Yêu cầu chứng chỉ ký iOS")
                                    .font(.subheadline.weight(.semibold))
                                Text(reason)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                // Phương thức cài đặt thẳng về máy
                Section {
                    Picker(
                        "Cách cài đặt",
                        selection: Binding(
                            get: { certs.installMethod },
                            set: { certs.setInstallMethod($0) }
                        )
                    ) {
                        ForEach(DirectInstallMethod.allCases) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }

                    if certs.requiresSigningServer {
                        TextField(
                            "https://sign.domaincuaban.com/api/sign (bắt buộc)",
                            text: Binding(
                                get: { certs.signingServerURL },
                                set: { certs.setSigningServerURL($0) }
                            )
                        )
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    }
                } header: {
                    Text("Phương thức cài đặt trực tiếp về máy")
                } footer: {
                    switch certs.installMethod {
                    case .directInstall:
                        Text("Ký trực tiếp ngay trên iPhone (ZsignSwift) rồi tự động bật hộp thoại iOS cài thẳng ra Màn hình chính — không cần server ký ngoài.")
                    case .otaSigningServer:
                        Text("Gửi .ipa + .p12 + .mobileprovision + mật khẩu lên Server ký HTTPS riêng của bạn rồi bật hộp thoại cài đặt iOS.")
                    case .trollStoreLocal:
                        Text("Chỉ dành cho máy đã cài TrollStore: phát máy chủ cục bộ 127.0.0.1 và mở thẳng sang TrollStore.")
                    case .shareIPA:
                        Text("Đóng gói file .ipa và mở bảng Chia sẻ sang ESign / Feather / Tệp.")
                    }
                }

                // Nếu mở từ cổng cài đặt và đã có sẵn chứng chỉ hợp lệ -> cho dùng ngay
                if certs.hasPendingInstallAction && certs.hasUsableCertificate, let active = certs.activeCertificate {
                    Section("Chứng chỉ sẵn sàng") {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Label(active.displayName, systemImage: "checkmark.seal.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.green)
                                Spacer()
                                Text(active.provision.profileType.rawValue)
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(Color.blue.opacity(0.16), in: Capsule())
                                    .foregroundStyle(Color.blue)
                            }
                            Text(active.commonName)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            Text(active.statusLabel)
                                .font(.caption2)
                                .foregroundStyle(Color.green)

                            Button {
                                certs.confirmExistingCertificateAndProceed()
                            } label: {
                                Label("Dùng chứng chỉ này & Cài về máy ngay", systemImage: "arrow.down.app.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.glassProminent)
                            .buttonBorderShape(.capsule)
                            .tint(Color.blue)
                            .padding(.top, 4)
                        }
                        .padding(.vertical, 2)
                    }
                }

                Section {
                    // 1. Chọn tệp .p12
                    Button {
                        Haptics.light()
                        NativeFilePicker.shared.pick(types: NativeFilePicker.p12Types) { urls in
                            if let first = urls.first {
                                pickedP12URL = first
                                certs.importErrorMessage = nil
                                Haptics.light()
                            }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: pickedP12URL == nil ? "key.viewfinder" : "checkmark.circle.fill")
                                .foregroundStyle(pickedP12URL == nil ? Color.blue : Color.green)
                                .font(.title3)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Tệp chứng chỉ (.p12)")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(pickedP12URL?.lastPathComponent ?? "Bấm để chọn file .p12 từ app Tệp")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(pickedP12URL == nil ? Color.secondary : Color.green)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "folder.badge.plus")
                                .foregroundStyle(.secondary)
                        }
                    }

                    // 2. Chọn tệp .mobileprovision
                    Button {
                        Haptics.light()
                        NativeFilePicker.shared.pick(types: NativeFilePicker.mobileProvisionTypes) { urls in
                            if let first = urls.first {
                                pickedProvisionURL = first
                                certs.importErrorMessage = nil
                                Haptics.light()
                            }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: pickedProvisionURL == nil ? "doc.badge.gearshape" : "checkmark.circle.fill")
                                .foregroundStyle(pickedProvisionURL == nil ? Color.blue : Color.green)
                                .font(.title3)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Tệp hồ sơ (.mobileprovision)")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(pickedProvisionURL?.lastPathComponent ?? "Bấm để chọn file .mobileprovision")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(pickedProvisionURL == nil ? Color.secondary : Color.green)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "folder.badge.plus")
                                .foregroundStyle(.secondary)
                        }
                    }

                    // 3. Mật khẩu .p12
                    HStack(spacing: 8) {
                        Image(systemName: "lock.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 22)

                        if showPassword {
                            TextField("Nhập mật khẩu tệp .p12 (bắt buộc)", text: $p12Password)
                                .font(.subheadline.monospaced())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } else {
                            SecureField("Nhập mật khẩu tệp .p12 (bắt buộc)", text: $p12Password)
                                .font(.subheadline.monospaced())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }

                        Button {
                            showPassword.toggle()
                        } label: {
                            Image(systemName: showPassword ? "eye.slash" : "eye")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }

                    // 4. Tên gợi nhớ (tùy chọn)
                    HStack(spacing: 8) {
                        Image(systemName: "tag.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 22)
                        TextField("Tên gợi nhớ (tùy chọn, vd: Cert Cá Nhân)", text: $customCertName)
                            .font(.subheadline)
                    }

                    if let err = certs.importErrorMessage {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(Color.red)
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(Color.red)
                        }
                    }

                    Button {
                        NativeFilePicker.dismissKeyboard()
                        certs.importAndVerify(
                            p12URL: pickedP12URL,
                            provisionURL: pickedProvisionURL,
                            password: p12Password,
                            customName: customCertName
                        )
                    } label: {
                        HStack(spacing: 8) {
                            if certs.isValidatingImport {
                                ProgressView()
                                    .tint(.white)
                                    .controlSize(.small)
                            } else {
                                Image(systemName: certs.hasPendingInstallAction ? "arrow.down.app.fill" : "checkmark.shield.fill")
                            }
                            Text(
                                certs.isValidatingImport
                                    ? "Đang xác thực .p12 & .mobileprovision..."
                                    : (certs.hasPendingInstallAction ? "Xác thực & Cài về máy" : "Xác thực & Lưu chứng chỉ")
                            )
                            .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 3)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .tint(Color.blue)
                    .disabled(!canSubmitImport)
                } header: {
                    Text("Nhập bộ chứng chỉ mới (.p12 + .mobileprovision)")
                } footer: {
                    Text("Ứng dụng xác thực thật tệp .p12 bằng Apple Security Framework và lưu mật khẩu mã hóa an toàn trong iOS Keychain.")
                }

                if !certs.certificates.isEmpty {
                    Section("Kho chứng chỉ đã lưu (\(certs.certificates.count))") {
                        ForEach(certs.certificates) { cert in
                            let isSelected = certs.activeCertificate?.id == cert.id
                            Button {
                                certs.selectCertificate(cert.id)
                            } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(isSelected ? Color.blue : Color.secondary)
                                        .padding(.top, 2)

                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(cert.displayName)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text(cert.provision.profileType.rawValue)
                                                .font(.system(size: 10, weight: .bold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.blue.opacity(0.14), in: Capsule())
                                                .foregroundStyle(Color.blue)
                                        }

                                        Text(cert.commonName)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)

                                        HStack(spacing: 8) {
                                            Text("Team: \(cert.provision.teamIdentifier)")
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                            Text("•")
                                                .foregroundStyle(.tertiary)
                                            Text(cert.statusLabel)
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(cert.isExpired ? Color.red : Color.green)
                                        }

                                        if cert.provision.provisionedDeviceCount > 0 {
                                            Text("Hỗ trợ \(cert.provision.provisionedDeviceCount) thiết bị UDID")
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.vertical, 2)
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    certs.deleteCertificate(cert)
                                } label: {
                                    Label("Xóa", systemImage: "trash")
                                }
                            }
                        }
                    }
                }

                Section("Tùy chọn nhúng chứng chỉ") {
                    Toggle(
                        "Nhúng embedded.mobileprovision vào .app",
                        isOn: Binding(
                            get: { certs.embedProvisionOnExport },
                            set: { certs.setEmbedProvisionOnExport($0) }
                        )
                    )
                    Toggle(
                        "Đồng bộ Bundle ID cố định từ profile (nếu có)",
                        isOn: Binding(
                            get: { certs.syncFixedBundleIDOnExport },
                            set: { certs.setSyncFixedBundleIDOnExport($0) }
                        )
                    )
                }
            }
            .navigationTitle(certs.hasPendingInstallAction ? "Xác thực Chứng chỉ" : "Kho Chứng chỉ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(certs.hasPendingInstallAction ? "Hủy" : "Đóng") {
                        certs.cancelGate()
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - Multi-Session Chat History Sheet
struct ChatHistorySheet: View {
    let chat: AIChatStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if chat.sessionSummaries.isEmpty {
                    ContentUnavailableView(
                        "Chưa có lịch sử chat",
                        systemImage: "bubble.left.and.bubble.right",
                        description: Text("Các cuộc trò chuyện sẽ tự động được lưu khi bạn gửi tin nhắn.")
                    )
                } else {
                    List {
                        ForEach(chat.sessionSummaries) { session in
                            Button {
                                Task {
                                    await chat.switchToSession(id: session.id)
                                    dismiss()
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(session.title)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            if session.id == chat.currentSessionID {
                                                Text("Đang mở")
                                                    .font(.system(size: 10, weight: .bold))
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color.accentColor.opacity(0.18), in: Capsule())
                                                    .foregroundStyle(.tint)
                                            }
                                        }

                                        if !session.preview.isEmpty {
                                            Text(session.preview)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(2)
                                        }

                                        Text("\(session.messageCount) tin nhắn • \(session.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.vertical, 2)
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    chat.deleteSession(id: session.id)
                                } label: {
                                    Label("Xóa", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Lịch sử trò chuyện")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        chat.startNewSession()
                        dismiss()
                    } label: {
                        Label("Mới", systemImage: "plus")
                    }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Xong") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Model & API Selector Sheet
struct AIModelSelectorSheet: View {
    let config: APIConfigStore
    @Environment(\.dismiss) private var dismiss

    @State private var editingDepth: AIContextDepth = .fast
    @State private var customModelInput = ""
    @State private var modelSearchText = ""

    private var activeProvider: AIProvider { config.selectedProvider }
    private var validationState: KeyValidationState { config.validationState(for: activeProvider) }

    private var displayedModels: [String] {
        let all = config.availableModels(for: activeProvider)
        let q = modelSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return all }
        return all.filter { $0.localizedCaseInsensitiveContains(q) }
    }

    private var selectedModelForEditingDepth: String {
        config.model(for: activeProvider, depth: editingDepth)
    }

    private var detectedProviderMismatch: AIProvider? {
        guard let detected = AIProvider.detectProvider(fromKey: config.currentAPIKey),
              detected != activeProvider else { return nil }
        return detected
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("1. Nhà cung cấp AI API") {
                    ForEach(AIProvider.allCases) { provider in
                        Button {
                            config.switchProvider(provider)
                            modelSearchText = ""
                        } label: {
                            HStack {
                                Label(provider.rawValue, systemImage: provider.icon)
                                    .foregroundStyle(.primary)
                                Spacer()
                                statusPill(for: provider)
                                if activeProvider == provider {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.tint)
                                }
                            }
                        }
                    }
                }

                Section {
                    SecureField(
                        activeProvider.keyPlaceholder,
                        text: Binding(
                            get: { config.apiKey(for: activeProvider) },
                            set: { config.updateAPIKey($0, for: activeProvider) }
                        )
                    )
                    .font(.subheadline.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                    if let suggested = detectedProviderMismatch {
                        Button {
                            let pastedKey = config.currentAPIKey
                            config.updateAPIKey("", for: activeProvider)
                            config.switchProvider(suggested)
                            config.updateAPIKey(pastedKey, for: suggested)
                        } label: {
                            Label("Key này giống của \(suggested.rawValue) — Chuyển nhanh", systemImage: "arrow.triangle.swap")
                                .font(.caption.weight(.semibold))
                        }
                    }

                    if activeProvider == .gemini {
                        Picker(
                            "Cổng kết nối",
                            selection: Binding(
                                get: { config.geminiEndpointMode },
                                set: { config.setGeminiEndpointMode($0) }
                            )
                        ) {
                            ForEach(GeminiEndpointMode.allCases) { m in
                                Text(m.rawValue).tag(m)
                            }
                        }
                    }

                    if activeProvider == .custom {
                        TextField(
                            "https://.../v1/chat/completions",
                            text: Binding(
                                get: { config.customEndpoint },
                                set: { config.setCustomEndpoint($0) }
                            )
                        )
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    }

                    validationBanner

                    Button {
                        Haptics.light()
                        config.scanModels(for: activeProvider, userInitiated: true)
                    } label: {
                        HStack {
                            Label(isScanning ? "Đang quét model khả dụng..." : "Quét lại", systemImage: "arrow.clockwise")
                            Spacer()
                            if isScanning { ProgressView() }
                        }
                    }
                    .disabled(isScanning || !config.hasKey(for: activeProvider))
                } header: {
                    Text("2. API Key (Lưu an toàn trong Keychain)")
                } footer: {
                    Text("Khi dán API Key, app tự kiểm tra key, liệt kê model thực sự dùng được và tự chọn cặp model Nhanh / Sâu.")
                }

                Section("3. Model cho chế độ Nhanh & Sâu (\(displayedModels.count))") {
                    Picker("Đang gán cho", selection: $editingDepth) {
                        Text("Nhanh (\(config.model(for: activeProvider, depth: .fast)))")
                            .tag(AIContextDepth.fast)
                        Text("Sâu (\(config.model(for: activeProvider, depth: .deep)))")
                            .tag(AIContextDepth.deep)
                    }
                    .pickerStyle(.segmented)

                    if config.availableModels(for: activeProvider).count > 8 {
                        TextField("Lọc tên model...", text: $modelSearchText)
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    ForEach(displayedModels, id: \.self) { m in
                        Button {
                            config.setModel(m, for: activeProvider, depth: editingDepth)
                        } label: {
                            HStack {
                                Text(m)
                                    .font(.subheadline.monospaced())
                                    .foregroundStyle(.primary)
                                Spacer()
                                if config.model(for: activeProvider, depth: .fast) == m {
                                    Text("Nhanh")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.blue.opacity(0.16), in: Capsule())
                                        .foregroundStyle(Color.blue)
                                }
                                if config.model(for: activeProvider, depth: .deep) == m {
                                    Text("Sâu")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.purple.opacity(0.16), in: Capsule())
                                        .foregroundStyle(Color.purple)
                                }
                                if selectedModelForEditingDepth == m {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.tint)
                                }
                            }
                        }
                    }

                    HStack {
                        TextField("Nhập tên model tùy chỉnh...", text: $customModelInput)
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Dùng") {
                            let clean = customModelInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !clean.isEmpty {
                                config.setModel(clean, for: activeProvider, depth: editingDepth)
                                customModelInput = ""
                            }
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .disabled(customModelInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .navigationTitle("Chọn Model & API")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Xong") { dismiss() }
                }
            }
            .onAppear {
                editingDepth = config.contextDepth
            }
        }
    }

    private var isScanning: Bool {
        if case .scanning = validationState { return true }
        return false
    }

    @ViewBuilder
    private var validationBanner: some View {
        switch validationState {
        case .empty:
            EmptyView()
        case .scanning:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Đang xác thực key & quét model khả dụng...")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .valid(let count, let note):
            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(Color.green)
                Text(note == nil ? "Key hợp lệ • \(count) model khả dụng" : "Key hợp lệ (\(note!)) • \(count) model")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.green)
            }
        case .invalid(let msg):
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.red)
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(Color.red)
            }
        }
    }

    @ViewBuilder
    private func statusPill(for provider: AIProvider) -> some View {
        switch config.validationState(for: provider) {
        case .empty:
            EmptyView()
        case .scanning:
            ProgressView().controlSize(.mini)
        case .valid(let count, _):
            Text("\(count) model")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.green)
        case .invalid:
            Text("Lỗi key")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.red)
        }
    }
}
// === HẾT PHẦN 4/5 ===
// ============================================================================
// TUEEHUB IPA STUDIO v7.1 — PHẦN 5/5 (PHẦN CUỐI — ĐÃ FIX FULL XCODE 26.6)
// Dán nối tiếp ngay sau dòng "// === HẾT PHẦN 4/5 ==="
// ============================================================================

// MARK: - Tab 1: IPA Overview, Direct App Install Gate, Mach-O Inspector & Mod Tools (v7.1)
struct IPAOverviewTab: View {
    let store: IPAWorkspaceStore
    let certs: CertificateStore

    @State private var editName = ""
    @State private var editBundleID = ""
    @State private var editVersion = ""
    @State private var editMinOS = ""
    @State private var editFileSharing = false
    @State private var removeDeviceLimit = false
    @State private var showDylibInjectDialog = false

    private let iconShape = RoundedRectangle(cornerRadius: 16, style: .continuous)

    var body: some View {
        NavigationStack {
            Group {
                if let sum = store.summary {
                    List {
                        Section {
                            VStack(spacing: 16) {
                                HStack(spacing: 14) {
                                    if let img = store.appIconImage {
                                        Image(uiImage: img)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 66, height: 66)
                                            .clipShape(iconShape)
                                            .overlay(iconShape.strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.6))
                                            .id(store.iconRefreshID)
                                    } else {
                                        Image(systemName: "app.dashed")
                                            .font(.title)
                                            .foregroundStyle(.secondary)
                                            .frame(width: 66, height: 66)
                                            .background(Color(uiColor: .tertiarySystemFill), in: iconShape)
                                    }

                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(sum.displayName)
                                            .font(.title3.weight(.semibold))
                                            .lineLimit(1)
                                        Text(sum.bundleID)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)

                                        HStack(spacing: 6) {
                                            Text("v\(sum.version)")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 9)
                                                .padding(.vertical, 3)
                                                .background(Color.accentColor.opacity(0.18), in: Capsule())
                                                .foregroundStyle(.tint)

                                            if let enc = sum.machO?.isEncrypted {
                                                Text(enc ? "FairPlay Mã hóa" : "Đã giải mã")
                                                    .font(.caption2.weight(.semibold))
                                                    .padding(.horizontal, 9)
                                                    .padding(.vertical, 3)
                                                    .background((enc ? Color.red : Color.green).opacity(0.18), in: Capsule())
                                                    .foregroundStyle(enc ? Color.red : Color.green)
                                            }
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }

                                HStack(spacing: 10) {
                                    QuickStatTile(icon: "doc.on.doc", title: "Tệp", value: "\(sum.totalFilesCount)")
                                    QuickStatTile(icon: "cpu", title: "Kiến trúc", value: sum.machO?.architectures.first ?? "N/A")
                                    QuickStatTile(icon: "puzzlepiece.extension", title: "Dylib nhúng", value: "\(sum.machO?.injectedDylibs.count ?? 0)")
                                }

                                VStack(spacing: 8) {
                                    // Nút xanh dương Tải xuống & Cài thẳng về máy (bắt nhập .p12 + .mobileprovision + mật khẩu)
                                    Button {
                                        Haptics.medium()
                                        certs.requireCertificateAndExecute(
                                            reason: "Nhập chứng chỉ .p12, tệp .mobileprovision và mật khẩu để cài thẳng ứng dụng về máy."
                                        ) { cert in
                                            store.installEditedApp(
                                                using: cert,
                                                embedProvision: certs.embedProvisionOnExport,
                                                syncFixedBundleID: certs.syncFixedBundleIDOnExport,
                                                installMethod: certs.installMethod,
                                                signingServerURL: certs.signingServerURL
                                            )
                                        }
                                    } label: {
                                        HStack(spacing: 8) {
                                            Image(systemName: certs.hasUsableCertificate ? "arrow.down.app.fill" : "lock.shield.fill")
                                                .font(.body.weight(.semibold))
                                            Text(certs.hasUsableCertificate ? "Tải xuống & Cài về máy" : "Cài về máy (Nhập chứng chỉ)")
                                                .font(.headline)
                                        }
                                        .foregroundStyle(.white)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 2)
                                    }
                                    .buttonStyle(.glassProminent)
                                    .buttonBorderShape(.capsule)
                                    .tint(Color.blue)
                                    .controlSize(.large)

                                    Button {
                                        Haptics.light()
                                        certs.openCertificateManager()
                                    } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: certs.hasUsableCertificate ? "checkmark.seal.fill" : "signature")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(certs.hasUsableCertificate ? Color.green : Color.blue)
                                            Text(
                                                certs.hasUsableCertificate
                                                    ? "Chứng chỉ: \(certs.activeCertificate?.displayName ?? "") • \(certs.activeCertificate?.statusLabel ?? "")"
                                                    : "Chưa gắn chứng chỉ .p12 & .mobileprovision — Bấm để nhập"
                                            )
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        }
                                        .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 6)
                        }

                        // Kiểm tra nhanh độ sẵn sàng Sideload
                        Section("Kiểm tra Sideload") {
                            ForEach(sum.sideloadChecklist) { item in
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: item.passed ? "checkmark.circle.fill" : (item.isCritical ? "xmark.octagon.fill" : "exclamationmark.triangle.fill"))
                                        .foregroundStyle(item.passed ? Color.green : (item.isCritical ? Color.red : Color.orange))
                                        .font(.body)
                                        .padding(.top, 1)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.title)
                                            .font(.subheadline.weight(.medium))
                                        Text(item.detail)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }

                        if let m = sum.machO {
                            Section("Mach-O & Binary (\(m.executableName))") {
                                LabeledContent("Dung lượng Binary", value: ByteCountFormatter.string(fromByteCount: m.fileSizeBytes, countStyle: .file))
                                LabeledContent("SHA-256", value: sum.sha256Short)
                                if let sdk = m.sdkVersion {
                                    LabeledContent("SDK / MinOS", value: "iOS \(sdk) / \(m.minOSVersion ?? "N/A")")
                                }
                                NavigationLink {
                                    DylibListView(machO: m)
                                } label: {
                                    LabeledContent("Thư viện Dylib", value: "\(m.injectedDylibs.count) nhúng • \(m.linkedDylibs.count) tổng")
                                }
                                NavigationLink {
                                    FrameworksManagerView(store: store)
                                } label: {
                                    LabeledContent("Quản lý Frameworks", value: "\(sum.frameworkNames.count) mục")
                                }
                                NavigationLink {
                                    EntitlementsViewer(store: store, xml: m.entitlementsXML)
                                } label: {
                                    LabeledContent("Entitlements", value: m.entitlementsXML == nil ? "Không có" : "Xem XML")
                                }
                                NavigationLink {
                                    BinaryURLScannerView(store: store)
                                } label: {
                                    LabeledContent("URL trong Binary", value: store.scannedBinaryURLs.isEmpty ? "Quét" : "\(store.scannedBinaryURLs.count) link")
                                }
                            }
                        }

                        Section("Info.plist") {
                            LabeledFieldRow(label: "Tên app", text: $editName, placeholder: "Tên hiển thị")
                            LabeledFieldRow(label: "Bundle ID", text: $editBundleID, placeholder: "com.example.app", isCode: true)
                            LabeledFieldRow(label: "Version", text: $editVersion, placeholder: "1.0", isCode: true)
                            LabeledFieldRow(label: "Min iOS", text: $editMinOS, placeholder: "15.0", isCode: true)
                            Toggle("Chia sẻ tệp (UIFileSharing)", isOn: $editFileSharing)
                            if sum.hasSupportedDevicesLimit {
                                Toggle("Gỡ giới hạn thiết bị", isOn: $removeDeviceLimit)
                            }
                            Button {
                                store.applyManualEdits(
                                    name: editName,
                                    bundleID: editBundleID,
                                    version: editVersion,
                                    minOS: editMinOS,
                                    fileSharing: editFileSharing,
                                    removeDeviceLimit: removeDeviceLimit
                                )
                            } label: {
                                Text("Lưu Info.plist")
                                    .fontWeight(.semibold)
                                    .frame(maxWidth: .infinity)
                            }

                            NavigationLink {
                                URLSchemesEditorView(store: store)
                            } label: {
                                LabeledContent("Trình sửa URL Schemes", value: "\(sum.urlSchemeCount)")
                            }

                            NavigationLink {
                                FileDetailEditorView(
                                    node: IPAFileNode(
                                        url: sum.infoPlistURL,
                                        name: "Info.plist",
                                        relativePath: "Info.plist",
                                        isDirectory: false,
                                        sizeBytes: Int64((try? FileManager.default.attributesOfItem(atPath: sum.infoPlistURL.path)[.size] as? Int64) ?? 0)
                                    ),
                                    store: store
                                )
                            } label: {
                                Label("Mở sửa XML gốc của Info.plist", systemImage: "curlybraces")
                            }
                        }

                        Section("Công cụ Mod v7.1") {
                            Button {
                                Haptics.light()
                                showDylibInjectDialog = true
                            } label: {
                                Label("Inject .dylib vào Mach-O", systemImage: "syringe")
                            }

                            Button {
                                store.cleanAllForSideload()
                            } label: {
                                Label("Tối ưu Sideload 1 chạm", systemImage: "wand.and.stars")
                            }

                            Button {
                                store.enableIPadFullScreenSupport()
                            } label: {
                                Label("Mở khóa iPad toàn màn hình", systemImage: "ipad.and.iphone")
                            }

                            if sum.removableLprojCount > 0 {
                                Button {
                                    store.stripUnusedLocalizations()
                                } label: {
                                    Label("Xóa \(sum.removableLprojCount) gói ngôn ngữ thừa (.lproj)", systemImage: "globe.badge.chevron.backward")
                                }
                            }

                            Button {
                                Haptics.light()
                                NativeFilePicker.shared.pick(types: [.image, .png, .jpeg]) { urls in
                                    if let first = urls.first { store.replaceAppIconsBatch(with: first) }
                                }
                            } label: {
                                Label("Thay toàn bộ App Icon bằng 1 ảnh", systemImage: "app.badge.checkmark")
                            }

                            Button {
                                store.applyCloneSchemeFix()
                            } label: {
                                Label("Nhân bản App + Fix URL Schemes (\(sum.urlSchemeCount))", systemImage: "doc.on.doc")
                            }

                            Button {
                                store.applyBypassForceUpdate()
                            } label: {
                                Label("Giả lập Version 99.9.9", systemImage: "arrow.up.forward.circle")
                            }

                            if sum.hasPlugIns {
                                Button("Xóa PlugIns (\(sum.pluginNames.count))", role: .destructive) {
                                    store.removeFolderFromApp("PlugIns")
                                }
                            }
                            if sum.hasWatchDir {
                                Button("Xóa thư mục Watch", role: .destructive) {
                                    store.removeFolderFromApp("Watch")
                                }
                            }
                            if sum.hasCodeSignature {
                                Button("Xóa _CodeSignature", role: .destructive) {
                                    store.removeFolderFromApp("_CodeSignature")
                                }
                            }
                        }

                        Section("Kho IPA đã đóng gói") {
                            NavigationLink {
                                ExportedIPAsView(store: store)
                            } label: {
                                LabeledContent("Các bản IPA đã tạo", value: "\(store.exportedIPAs.count) tệp")
                            }
                        }

                        if let prov = sum.provisionSummary {
                            Section("Provisioning Profile đang nhúng") {
                                Text(prov).font(.caption.monospaced())
                            }
                        }

                        if !store.changeLog.isEmpty {
                            Section("Nhật ký (\(store.changeLog.count))") {
                                ForEach(store.changeLog.prefix(10), id: \.self) { log in
                                    Text(log).font(.caption.monospaced())
                                }
                            }
                        }
                    }
                    .onAppear {
                        syncForm(sum)
                        store.refreshExportedIPAs()
                    }
                    .onChange(of: sum.bundleID) { syncForm(sum) }
                    .onChange(of: sum.displayName) { syncForm(sum) }
                    .onChange(of: sum.version) { syncForm(sum) }
                    .confirmationDialog("Chọn kiểu Inject Dylib vào Mach-O", isPresented: $showDylibInjectDialog, titleVisibility: .visible) {
                        Button("LC_LOAD_DYLIB (Chuẩn)") {
                            NativeFilePicker.shared.pick { urls in
                                if let first = urls.first {
                                    store.injectDylibIntoBinary(dylibURL: first, weakLoad: false)
                                }
                            }
                        }
                        Button("LC_LOAD_WEAK_DYLIB (An toàn)") {
                            NativeFilePicker.shared.pick { urls in
                                if let first = urls.first {
                                    store.injectDylibIntoBinary(dylibURL: first, weakLoad: true)
                                }
                            }
                        }
                        Button("Hủy", role: .cancel) {}
                    } message: {
                        Text("Tệp .dylib sẽ được chép vào Frameworks/ và ghi thẳng lệnh tải vào header Mach-O.")
                    }
                } else {
                    ContentUnavailableView {
                        Label("IPA Studio v7.1", systemImage: "shippingbox.and.arrow.backward")
                    } description: {
                        Text("Nhập file .ipa để phân tích, mod bằng AI và cài thẳng ứng dụng về máy với chứng chỉ .p12 + .mobileprovision.")
                    } actions: {
                        VStack(spacing: 10) {
                            Button {
                                Haptics.light()
                                NativeFilePicker.shared.pick { urls in
                                    if let first = urls.first { store.importIPA(from: first) }
                                }
                            } label: {
                                Label("Nhập file .IPA", systemImage: "plus")
                                    .foregroundStyle(.white)
                            }
                            .buttonStyle(.glassProminent)
                            .buttonBorderShape(.capsule)
                            .controlSize(.large)

                            Button {
                                Haptics.light()
                                certs.openCertificateManager()
                            } label: {
                                Label(
                                    certs.hasUsableCertificate
                                        ? "Chứng chỉ: \(certs.activeCertificate?.displayName ?? "Sẵn sàng")"
                                        : "Nhập chứng chỉ (.p12 & .mobi)",
                                    systemImage: certs.hasUsableCertificate ? "checkmark.seal.fill" : "signature"
                                )
                                .font(.subheadline.weight(.semibold))
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.capsule)
                        }
                    }
                }
            }
            .navigationTitle("IPA Studio")
            .toolbar {
                if store.summary != nil {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(role: .destructive) {
                            store.clearWorkspace()
                        } label: {
                            Image(systemName: "trash")
                        }
                        .accessibilityLabel("Đóng workspace")
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Haptics.light()
                        certs.openCertificateManager()
                    } label: {
                        Image(systemName: certs.hasUsableCertificate ? "checkmark.seal.fill" : "signature")
                            .foregroundStyle(certs.hasUsableCertificate ? Color.green : Color.blue)
                    }
                    .accessibilityLabel("Quản lý chứng chỉ")
                }

                if store.canUndo {
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)

                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button {
                                store.performUndo()
                            } label: {
                                Label(
                                    "Hoàn tác: \(store.latestUndoLabel ?? "Bước gần nhất")",
                                    systemImage: "arrow.uturn.backward"
                                )
                            }

                            if store.undoCount > 1 {
                                Section("Lịch sử hoàn tác (\(store.undoCount) bước)") {
                                    ForEach(store.undoStack.reversed()) { step in
                                        Text(step.label)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.uturn.backward")
                                if store.undoCount > 1 {
                                    Text("\(store.undoCount)")
                                        .font(.caption2.weight(.bold).monospacedDigit())
                                }
                            }
                        } primaryAction: {
                            store.performUndo()
                        }
                        .accessibilityLabel("Hoàn tác (\(store.undoCount) bước)")
                    }
                }

                ToolbarSpacer(.fixed, placement: .topBarTrailing)

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Haptics.light()
                        NativeFilePicker.shared.pick { urls in
                            if let first = urls.first { store.importIPA(from: first) }
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Nhập file IPA")
                }
            }
        }
    }

    private func syncForm(_ sum: IPAWorkspaceSummary) {
        editName = sum.displayName
        editBundleID = sum.bundleID
        editVersion = sum.version
        editMinOS = sum.minOS
        editFileSharing = sum.fileSharingEnabled
        removeDeviceLimit = false
    }
}

// MARK: - v7.1 Subviews: URL Schemes Editor, Frameworks Manager & Exported IPAs Vault
struct URLSchemesEditorView: View {
    let store: IPAWorkspaceStore
    @State private var schemes: [String] = []
    @State private var newScheme: String = ""

    var body: some View {
        List {
            Section("Thêm URL Scheme mới") {
                HStack {
                    TextField("vd: myapp-clone", text: $newScheme)
                        .font(.subheadline.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Thêm") {
                        let clean = newScheme.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !clean.isEmpty, !schemes.contains(clean) else { return }
                        schemes.append(clean)
                        newScheme = ""
                        Haptics.light()
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .disabled(newScheme.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            Section("Danh sách URL Schemes (\(schemes.count))") {
                if schemes.isEmpty {
                    Text("Chưa có URL Scheme nào.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(schemes, id: \.self) { scheme in
                        Text("\(scheme)://")
                            .font(.subheadline.monospaced())
                    }
                    .onDelete { offsets in
                        schemes.remove(atOffsets: offsets)
                        Haptics.light()
                    }
                }
            }
        }
        .navigationTitle("URL Schemes")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Lưu") {
                    store.updateURLSchemes(schemes)
                }
            }
        }
        .onAppear {
            schemes = store.summary?.urlSchemes ?? []
        }
    }
}

struct FrameworksManagerView: View {
    let store: IPAWorkspaceStore

    private var frameworks: [String] {
        store.summary?.frameworkNames ?? []
    }

    var body: some View {
        List {
            if frameworks.isEmpty {
                ContentUnavailableView(
                    "Thư mục Frameworks trống",
                    systemImage: "puzzlepiece.extension",
                    description: Text("Chưa có .dylib hoặc .framework nào trong thư mục Frameworks/.")
                )
            } else {
                Section("Tệp trong Frameworks/ (\(frameworks.count))") {
                    ForEach(frameworks, id: \.self) { name in
                        HStack(spacing: 10) {
                            Image(systemName: name.hasSuffix(".dylib") ? "syringe.fill" : "shippingbox.fill")
                                .foregroundStyle(name.hasSuffix(".dylib") ? Color.purple : Color.blue)
                            Text(name)
                                .font(.subheadline.monospaced())
                                .lineLimit(1)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                store.removeFrameworkItem(named: name)
                            } label: {
                                Label("Xóa", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Frameworks")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct ExportedIPAsView: View {
    let store: IPAWorkspaceStore

    var body: some View {
        List {
            if store.exportedIPAs.isEmpty {
                ContentUnavailableView(
                    "Chưa có IPA nào được xuất",
                    systemImage: "tray",
                    description: Text("Các bản .ipa bạn đóng gói sẽ được lưu lại tại đây để chia sẻ bất cứ lúc nào.")
                )
            } else {
                ForEach(store.exportedIPAs) { item in
                    HStack(spacing: 12) {
                        Image(systemName: "shippingbox.fill")
                            .font(.title3)
                            .foregroundStyle(Color.blue)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.fileName)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text("\(item.formattedSize) • \(item.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Button {
                            Haptics.light()
                            NativeShareHelper.share(url: item.url)
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            store.deleteExportedIPA(item)
                        } label: {
                            Label("Xóa", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .navigationTitle("Kho IPA đã đóng gói")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !store.exportedIPAs.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Xóa hết", role: .destructive) {
                        store.clearExportedIPAs()
                    }
                }
            }
        }
        .onAppear {
            store.refreshExportedIPAs()
        }
    }
}

struct QuickStatTile: View {
    let icon: String
    let title: String
    let value: String

    private let tileShape = RoundedRectangle(cornerRadius: 14, style: .continuous)

    var body: some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.subheadline.weight(.semibold).monospaced())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.caption2)
                Text(title)
                    .font(.caption2)
            }
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .padding(.horizontal, 6)
        .background(Color(uiColor: .tertiarySystemFill), in: tileShape)
        .overlay(tileShape.strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5))
    }
}

struct EntitlementsViewer: View {
    let store: IPAWorkspaceStore
    let xml: String?

    var body: some View {
        Group {
            if let xml {
                List {
                    Section {
                        Toggle("Gửi Entitlements này cho AI", isOn: Bindable(store).includeEntitlementsInAI)
                        Button {
                            UIPasteboard.general.string = xml
                            Haptics.light()
                            store.showToast("Đã copy Entitlements XML")
                        } label: {
                            Label("Sao chép toàn bộ XML", systemImage: "doc.on.doc")
                        }
                    }

                    Section("Nội dung Entitlements") {
                        Text(xml)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
            } else {
                ContentUnavailableView(
                    "Không có Entitlements",
                    systemImage: "lock.slash",
                    description: Text("Binary không có khối LC_CODE_SIGNATURE chứa Entitlements nhúng.")
                )
            }
        }
        .navigationTitle("Entitlements")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct BinaryURLScannerView: View {
    let store: IPAWorkspaceStore
    @State private var searchText = ""

    var filtered: [String] {
        guard !searchText.isEmpty else { return store.scannedBinaryURLs }
        return store.scannedBinaryURLs.filter { $0.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        List {
            Section {
                Button {
                    store.scanBinaryStrings()
                } label: {
                    HStack {
                        Label(store.isScanningBinary ? "Đang quét file Binary..." : "Quét toàn bộ URL trong Mach-O", systemImage: "magnifyingglass.circle.fill")
                        Spacer()
                        if store.isScanningBinary { ProgressView() }
                    }
                }
                .disabled(store.isScanningBinary)

                if !store.scannedBinaryURLs.isEmpty {
                    Toggle("Gửi danh sách URL này cho AI", isOn: Bindable(store).includeBinaryURLsInAI)
                }
            }

            if !filtered.isEmpty {
                Section("Phát hiện \(filtered.count) đường dẫn") {
                    ForEach(filtered, id: \.self) { url in
                        Text(url)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .contextMenu {
                                Button {
                                    UIPasteboard.general.string = url
                                    Haptics.light()
                                    store.showToast("Đã copy URL")
                                } label: {
                                    Label("Copy URL", systemImage: "doc.on.doc")
                                }
                            }
                    }
                }
            }
        }
        .navigationTitle("URL trong Binary")
        .searchable(text: $searchText, prompt: "Lọc domain...")
        .onAppear {
            if store.scannedBinaryURLs.isEmpty {
                store.scanBinaryStrings()
            }
        }
    }
}

struct LabeledFieldRow: View {
    let label: String
    @Binding var text: String
    let placeholder: String
    var isCode: Bool = false

    var body: some View {
        HStack {
            Text(label)
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            TextField(placeholder, text: $text)
                .multilineTextAlignment(.trailing)
                .font(isCode ? .subheadline.monospaced() : .subheadline)
                .autocorrectionDisabled()
                .textInputAutocapitalization(isCode ? .never : .sentences)
        }
    }
}

struct DylibListView: View {
    let machO: MachOInfo

    var body: some View {
        List {
            Section("Dylib / Tweak nhúng trong gói (\(machO.injectedDylibs.count))") {
                if machO.injectedDylibs.isEmpty {
                    Text("Không phát hiện dylib tùy chỉnh / tweak nào.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(machO.injectedDylibs, id: \.self) { path in
                        Text(path).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            }

            if !machO.rpaths.isEmpty {
                Section("LC_RPATH") {
                    ForEach(machO.rpaths, id: \.self) { r in
                        Text(r).font(.caption.monospaced())
                    }
                }
            }

            Section("Toàn bộ thư viện liên kết (\(machO.linkedDylibs.count))") {
                ForEach(machO.linkedDylibs, id: \.self) { path in
                    Text(path).font(.caption2.monospaced()).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Mach-O Dylibs")
    }
}

// MARK: - Tab 3: Deep IPA File Explorer (v7.1: Đổi tên, Tìm & Thay thế, Undo & Xuất lẻ)
struct FileExplorerTab: View {
    let store: IPAWorkspaceStore

    var body: some View {
        NavigationStack {
            if let sum = store.summary {
                FolderBrowserView(
                    folderURL: sum.appBundleURL,
                    appBundleURL: sum.appBundleURL,
                    title: sum.appBundleURL.lastPathComponent,
                    isRoot: true,
                    store: store
                )
            } else {
                ContentUnavailableView(
                    "Chưa có file IPA",
                    systemImage: "folder.badge.questionmark",
                    description: Text("Vào tab IPA để nhập file .ipa trước.")
                )
                .navigationTitle("Tệp IPA")
            }
        }
    }
}

struct FolderBrowserView: View {
    let folderURL: URL
    let appBundleURL: URL
    let title: String
    var isRoot: Bool = false
    let store: IPAWorkspaceStore

    @State private var searchText = ""
    @State private var items: [IPAFileNode] = []
    @State private var deepResults: [IPAFileNode] = []
    @State private var isLoading = false
    @State private var refreshTick = 0
    @State private var searchTask: Task<Void, Never>?
    @State private var showCreateAlert = false
    @State private var createIsDirectory = false
    @State private var newItemName = ""
    @State private var renamingNode: IPAFileNode?
    @State private var renameText = ""

    var displayedItems: [IPAFileNode] {
        if !searchText.isEmpty && isRoot {
            return deepResults
        }
        guard !searchText.isEmpty else { return items }
        return items.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        List {
            if isLoading && displayedItems.isEmpty {
                HStack {
                    Spacer()
                    ProgressView("Đang đọc thư mục...")
                    Spacer()
                }
                .listRowBackground(Color.clear)
            } else {
                ForEach(displayedItems) { node in
                    Group {
                        if node.isDirectory {
                            NavigationLink {
                                FolderBrowserView(
                                    folderURL: node.url,
                                    appBundleURL: appBundleURL,
                                    title: node.name,
                                    isRoot: false,
                                    store: store
                                )
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: node.iconName).foregroundStyle(node.iconColor)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(node.name).lineLimit(1)
                                        if isRoot && !searchText.isEmpty {
                                            Text(node.relativePath)
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                            }
                        } else {
                            NavigationLink {
                                FileDetailEditorView(node: node, store: store)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: node.iconName).foregroundStyle(node.iconColor)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(node.name).lineLimit(1)
                                        Text(isRoot && !searchText.isEmpty ? "\(node.relativePath) • \(node.formattedSize)" : node.formattedSize)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if store.pinnedFilesForAI.contains(node.relativePath) {
                                        Image(systemName: "sparkles")
                                            .font(.caption)
                                            .foregroundStyle(Color.purple)
                                    }
                                }
                            }
                        }
                    }
                    .contextMenu {
                        Button {
                            renamingNode = node
                            renameText = node.name
                        } label: {
                            Label("Đổi tên", systemImage: "pencil")
                        }

                        Button {
                            UIPasteboard.general.string = node.relativePath
                            Haptics.light()
                            store.showToast("Đã copy đường dẫn: \(node.relativePath)")
                        } label: {
                            Label("Sao chép đường dẫn", systemImage: "doc.on.doc")
                        }

                        if !node.isDirectory {
                            Button {
                                Haptics.light()
                                NativeShareHelper.share(url: node.url)
                            } label: {
                                Label("Chia sẻ tệp", systemImage: "square.and.arrow.up")
                            }
                        }
                    }
                }
                .onDelete { offsets in
                    let targets = offsets.map { displayedItems[$0].url }
                    let label = targets.count == 1 ? "Xóa \(targets[0].lastPathComponent)" : "Xóa \(targets.count) mục"
                    let backupDir = store.undoBackupDir
                    Task {
                        let step = await Task.detached(priority: .userInitiated) { () -> UndoStep? in
                            let s = IPAWorkspaceStore.createUndoStep(label: label, for: targets, rootBackupDir: backupDir)
                            for url in targets {
                                try? FileManager.default.removeItem(at: url)
                            }
                            return s
                        }.value
                        store.pushUndoStep(step)
                        store.changeLog.insert("✓ \(label)", at: 0)
                        refreshTick += 1
                        store.refreshWorkspace()
                        Haptics.light()
                    }
                }
            }
        }
        .navigationTitle(title)
        .searchable(text: $searchText, prompt: isRoot ? "Tìm toàn bộ tệp trong .app..." : "Lọc tệp trong thư mục...")
        .task(id: refreshTick) {
            isLoading = true
            let dir = folderURL
            let bundle = appBundleURL
            let loaded = await Task.detached(priority: .userInitiated) {
                IPAWorkspaceStore.listDirectory(dir, appBundleURL: bundle)
            }.value
            items = loaded
            isLoading = false
        }
        .onChange(of: searchText) {
            guard isRoot else { return }
            searchTask?.cancel()
            let query = searchText
            guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                deepResults = []
                return
            }
            let rootURL = folderURL
            searchTask = Task {
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled else { return }
                let hits = await Task.detached(priority: .userInitiated) {
                    IPAWorkspaceStore.searchAllFiles(in: rootURL, query: query)
                }.value
                if !Task.isCancelled && searchText == query {
                    deepResults = hits
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        Haptics.light()
                        NativeFilePicker.shared.pick(allowsMultiple: true) { urls in
                            store.injectFiles(urls, into: folderURL) {
                                refreshTick += 1
                            }
                        }
                    } label: {
                        Label("Chèn tệp từ máy", systemImage: "doc.badge.plus")
                    }

                    Divider()

                    Button {
                        createIsDirectory = false
                        newItemName = ""
                        showCreateAlert = true
                    } label: {
                        Label("Tạo tệp mới...", systemImage: "doc.fill.badge.plus")
                    }

                    Button {
                        createIsDirectory = true
                        newItemName = ""
                        showCreateAlert = true
                    } label: {
                        Label("Tạo thư mục mới...", systemImage: "folder.badge.plus")
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Thêm hoặc tạo tệp")
            }
        }
        .alert(createIsDirectory ? "Tạo thư mục mới" : "Tạo tệp mới", isPresented: $showCreateAlert) {
            TextField(createIsDirectory ? "Tên thư mục" : "vd: config.json", text: $newItemName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Tạo") {
                let name = newItemName
                store.createItem(named: name, isDirectory: createIsDirectory, in: folderURL) {
                    refreshTick += 1
                }
            }
            Button("Hủy", role: .cancel) {}
        }
        .alert("Đổi tên", isPresented: Binding(
            get: { renamingNode != nil },
            set: { if !$0 { renamingNode = nil } }
        )) {
            TextField("Tên mới", text: $renameText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Đổi tên") {
                if let target = renamingNode {
                    let updated = renameText
                    store.renameItem(at: target.url, to: updated) {
                        refreshTick += 1
                    }
                }
                renamingNode = nil
            }
            Button("Hủy", role: .cancel) { renamingNode = nil }
        }
    }
}

struct FileDetailEditorView: View {
    let node: IPAFileNode
    let store: IPAWorkspaceStore

    @State private var textContent = ""
    @State private var hexPreview = ""
    @State private var previewImage: UIImage?
    @State private var isPlist = false
    @State private var isLoading = true
    @State private var quickLookItem: QuickLookItem?
    @State private var showFindReplace = false
    @State private var findQuery = ""
    @State private var replaceQuery = ""

    private let previewShape = RoundedRectangle(cornerRadius: 20, style: .continuous)

    var isPinned: Bool {
        store.pinnedFilesForAI.contains(node.relativePath)
    }

    private var matchCount: Int {
        guard !findQuery.isEmpty else { return 0 }
        return textContent.components(separatedBy: findQuery).count - 1
    }

    var body: some View {
        Group {
            if isLoading {
                ProgressView("Đang đọc \(node.name)...")
            } else if node.isTextEditable {
                VStack(spacing: 0) {
                    if showFindReplace {
                        VStack(spacing: 8) {
                            HStack(spacing: 8) {
                                TextField("Tìm chuỗi...", text: $findQuery)
                                    .font(.caption.monospaced())
                                    .textFieldStyle(.roundedBorder)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                if !findQuery.isEmpty {
                                    Text("\(matchCount) kết quả")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(matchCount > 0 ? Color.green : Color.secondary)
                                }
                            }
                            HStack(spacing: 8) {
                                TextField("Thay thế bằng...", text: $replaceQuery)
                                    .font(.caption.monospaced())
                                    .textFieldStyle(.roundedBorder)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                Button("Thay hết") {
                                    guard !findQuery.isEmpty, matchCount > 0 else { return }
                                    let count = matchCount
                                    textContent = textContent.replacingOccurrences(of: findQuery, with: replaceQuery)
                                    Haptics.medium()
                                    store.showToast("Đã thay \(count) vị trí (nhớ bấm Lưu)")
                                }
                                .buttonStyle(.glassProminent)
                                .controlSize(.small)
                                .disabled(findQuery.isEmpty || matchCount == 0)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color(uiColor: .secondarySystemGroupedBackground))
                        Divider()
                    }

                    TextEditor(text: $textContent)
                        .font(.footnote.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
            } else if node.isImageFile {
                ScrollView {
                    VStack(spacing: 16) {
                        if let img = previewImage {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFit()
                                .frame(maxHeight: 320)
                                .clipShape(previewShape)
                                .overlay(previewShape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6))
                                .padding(.top, 20)
                            Text("\(Int(img.size.width * img.scale)) × \(Int(img.size.height * img.scale)) px • \(node.formattedSize)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Button {
                            Haptics.light()
                            NativeFilePicker.shared.pick(types: [.image, .png, .jpeg]) { urls in
                                if let picked = urls.first {
                                    store.replaceFile(at: node.url, with: picked, relativePath: node.relativePath) {
                                        Task { await reloadPreviewImage() }
                                    }
                                }
                            }
                        } label: {
                            Label("Thay ảnh này từ Tệp", systemImage: "photo.badge.arrow.down")
                                .font(.headline)
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                        .controlSize(.large)
                    }
                    .frame(maxWidth: .infinity)
                    .padding()
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Tệp nhị phân (\(node.formattedSize)) — 2KB Hex đầu tiên:")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(hexPreview)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }
            }
        }
        .navigationTitle(node.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if node.isTextEditable {
                        Button {
                            withAnimation(.snappy) {
                                showFindReplace.toggle()
                            }
                        } label: {
                            Label(showFindReplace ? "Ẩn Tìm & Thay thế" : "Tìm & Thay thế", systemImage: "magnifyingglass")
                        }
                    }

                    Button {
                        Haptics.light()
                        quickLookItem = QuickLookItem(url: node.url)
                    } label: {
                        Label("Xem nhanh QuickLook", systemImage: "eye")
                    }

                    Button {
                        Haptics.light()
                        NativeShareHelper.share(url: node.url)
                    } label: {
                        Label("Chia sẻ / Xuất tệp này", systemImage: "square.and.arrow.up")
                    }

                    if node.isTextEditable {
                        Divider()
                        Button {
                            store.togglePinForAI(node.relativePath)
                        } label: {
                            Label(
                                isPinned ? "Bỏ ghim khỏi AI" : "Ghim tệp cho AI",
                                systemImage: isPinned ? "sparkles.rectangle.stack.fill" : "sparkles"
                            )
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Tùy chọn tệp")
            }

            if node.isTextEditable {
                ToolbarSpacer(.fixed, placement: .topBarTrailing)

                ToolbarItem(placement: .confirmationAction) {
                    Button("Lưu") { saveFile() }
                }
            }
        }
        .sheet(item: $quickLookItem) { item in
            QuickLookPreviewSheet(url: item.url)
                .ignoresSafeArea()
        }
        .task {
            await loadFileAsync()
        }
    }

    private func reloadPreviewImage() async {
        let url = node.url
        let data = await Task.detached(priority: .userInitiated) {
            try? Data(contentsOf: url)
        }.value
        previewImage = data.flatMap { UIImage(data: $0) }
    }

    private func loadFileAsync() async {
        isLoading = true
        let fileURL = node.url
        let editable = node.isTextEditable
        let isImg = node.isImageFile
        let plistFlag = fileURL.pathExtension.lowercased() == "plist"
        isPlist = plistFlag

        if editable {
            let content = await Task.detached(priority: .userInitiated) { () -> String in
                if plistFlag, let xml = PlistHelper.plistToXMLString(url: fileURL) {
                    return xml
                } else if let str = try? String(contentsOf: fileURL, encoding: .utf8) {
                    return str
                } else {
                    return "// Không đọc được dưới dạng UTF-8"
                }
            }.value
            textContent = content
        } else if isImg {
            await reloadPreviewImage()
        } else {
            let hex = await Task.detached(priority: .userInitiated) { () -> String in
                guard let handle = try? FileHandle(forReadingFrom: fileURL),
                      let sample = try? handle.read(upToCount: 2048) else { return "" }
                try? handle.close()
                let bytes = [UInt8](sample)
                var lines: [String] = []
                for offset in stride(from: 0, to: bytes.count, by: 16) {
                    let end = min(offset + 16, bytes.count)
                    let slice = bytes[offset..<end]
                    let hexRow = slice.map { String(format: "%02X", $0) }.joined(separator: " ")
                    let paddedHex = hexRow.padding(toLength: 47, withPad: " ", startingAt: 0)
                    let ascii = slice.map { ($0 >= 32 && $0 <= 126) ? String(UnicodeScalar($0)) : "." }.joined()
                    lines.append("\(String(format: "%04X", offset)): \(paddedHex)  \(ascii)")
                }
                return lines.joined(separator: "\n")
            }.value
            hexPreview = hex
        }
        isLoading = false
    }

    private func saveFile() {
        let fileURL = node.url
        let relPath = node.relativePath
        let name = node.name
        let content = textContent
        let plistFlag = isPlist
        let backupDir = store.undoBackupDir

        Task {
            do {
                let step = try await Task.detached(priority: .userInitiated) {
                    let s = IPAWorkspaceStore.createUndoStep(label: "Sửa \(name)", for: [fileURL], rootBackupDir: backupDir)
                    if plistFlag {
                        try PlistHelper.validateAndSaveXMLPlist(content, to: fileURL)
                    } else {
                        try Data(content.utf8).write(to: fileURL, options: .atomic)
                    }
                    return s
                }.value
                store.pushUndoStep(step)
                store.changeLog.insert("✓ Đã sửa thủ công: \(relPath)", at: 0)
                store.refreshWorkspace()
                Haptics.success()
                store.showToast("Đã lưu \(name)")
            } catch {
                Haptics.error()
                store.showToast("Lỗi lưu tệp: \(error.localizedDescription)", isError: true)
            }
        }
    }
}

// MARK: - Tab 4: AI API, Chứng chỉ ký iOS & Cài đặt Hệ thống (v7.1)
struct APISettingsTab: View {
    let workspace: IPAWorkspaceStore
    let config: APIConfigStore
    let chat: AIChatStore
    let certs: CertificateStore

    @State private var cacheSizeText = "0 KB"

    var body: some View {
        NavigationStack {
            Form {
                // Chứng chỉ ký iOS (.p12 + .mobileprovision) & Phương thức cài thẳng
                Section {
                    if let active = certs.activeCertificate {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Label(active.displayName, systemImage: active.isExpired ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(active.isExpired ? Color.red : Color.green)
                                Spacer()
                                Text(active.provision.profileType.rawValue)
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(Color.blue.opacity(0.14), in: Capsule())
                                    .foregroundStyle(Color.blue)
                            }
                            Text(active.commonName)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                            Text("\(active.provision.teamIdentifier) • \(active.statusLabel)")
                                .font(.caption2)
                                .foregroundStyle(active.isExpired ? Color.red : Color.secondary)
                        }
                        .padding(.vertical, 2)
                    } else {
                        Label("Chưa nhập chứng chỉ .p12 & .mobileprovision", systemImage: "lock.shield")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        Haptics.light()
                        certs.openCertificateManager()
                    } label: {
                        Label(
                            certs.certificates.isEmpty ? "Nhập chứng chỉ (.p12 + .mobileprovision)" : "Quản lý kho chứng chỉ (\(certs.certificates.count))",
                            systemImage: "signature"
                        )
                    }

                    Picker(
                        "Cách cài về máy",
                        selection: Binding(
                            get: { certs.installMethod },
                            set: { certs.setInstallMethod($0) }
                        )
                    ) {
                        ForEach(DirectInstallMethod.allCases) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }

                    if certs.requiresSigningServer {
                        TextField(
                            "https://sign.domaincuaban.com/api/sign (bắt buộc)",
                            text: Binding(
                                get: { certs.signingServerURL },
                                set: { certs.setSigningServerURL($0) }
                            )
                        )
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    }

                    Toggle(
                        "Nhúng .mobileprovision khi đóng gói",
                        isOn: Binding(
                            get: { certs.embedProvisionOnExport },
                            set: { certs.setEmbedProvisionOnExport($0) }
                        )
                    )

                    Toggle(
                        "Đồng bộ Bundle ID cố định từ profile",
                        isOn: Binding(
                            get: { certs.syncFixedBundleIDOnExport },
                            set: { certs.setSyncFixedBundleIDOnExport($0) }
                        )
                    )
                } header: {
                    Text("Chứng chỉ ký iOS (.p12 & .mobileprovision)")
                } footer: {
                    Text("Bắt buộc có bộ chứng chỉ hợp lệ (file .p12, .mobileprovision và mật khẩu đúng) để mở khóa nút Tải xuống & Cài về máy.")
                }

                Section("AI đang hoạt động") {
                    LabeledContent("Nhà cung cấp", value: config.selectedProvider.rawValue)
                    LabeledContent("Model Nhanh", value: config.model(for: config.selectedProvider, depth: .fast))
                    LabeledContent("Model Sâu", value: config.model(for: config.selectedProvider, depth: .deep))

                    Picker(
                        "Chế độ hiện tại",
                        selection: Binding(
                            get: { config.contextDepth },
                            set: { config.switchDepth($0) }
                        )
                    ) {
                        ForEach(AIContextDepth.allCases) { d in
                            Text(d.rawValue).tag(d)
                        }
                    }

                    Toggle(
                        "Streaming hiện chữ trực tiếp",
                        isOn: Binding(
                            get: { config.useStreaming },
                            set: { config.setUseStreaming($0) }
                        )
                    )

                    if config.selectedProvider == .gemini {
                        Picker(
                            "Cổng Gemini",
                            selection: Binding(
                                get: { config.geminiEndpointMode },
                                set: { config.setGeminiEndpointMode($0) }
                            )
                        ) {
                            ForEach(GeminiEndpointMode.allCases) { m in
                                Text(m.rawValue).tag(m)
                            }
                        }
                    }
                }

                Section {
                    TextField(
                        "Ví dụ: Luôn giải thích thật súc tích, ưu tiên code Swift 6...",
                        text: Binding(
                            get: { config.customSystemInstruction },
                            set: { config.setCustomSystemInstruction($0) }
                        ),
                        axis: .vertical
                    )
                    .font(.subheadline)
                    .lineLimit(2...5)
                } header: {
                    Text("Chỉ dẫn tùy chỉnh cho AI (System Prompt)")
                } footer: {
                    Text("Gắn tự động vào mọi cuộc trò chuyện AI để tùy biến phong cách trả lời.")
                }

                Section {
                    ForEach(AIProvider.allCases) { provider in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Label(provider.rawValue, systemImage: provider.icon)
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                providerStatusView(for: provider)
                            }

                            HStack(spacing: 8) {
                                SecureField(
                                    provider.keyPlaceholder,
                                    text: Binding(
                                        get: { config.apiKey(for: provider) },
                                        set: { config.updateAPIKey($0, for: provider) }
                                    )
                                )
                                .font(.caption.monospaced())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()

                                if config.hasKey(for: provider) {
                                    Button {
                                        Haptics.light()
                                        config.scanModels(for: provider, userInitiated: true)
                                    } label: {
                                        Image(systemName: "arrow.clockwise")
                                            .font(.caption.weight(.semibold))
                                    }
                                    .buttonStyle(.glass)
                                    .controlSize(.mini)
                                    .accessibilityLabel("Quét lại model cho \(provider.rawValue)")
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("Kho API Key (Keychain mã hóa)")
                } footer: {
                    Text("Tất cả API Key và mật khẩu chứng chỉ được lưu an toàn bằng iOS Keychain, không lưu plain text.")
                }

                Section("Custom OpenAI-Compatible Endpoint") {
                    TextField(
                        "https://.../v1/chat/completions",
                        text: Binding(
                            get: { config.customEndpoint },
                            set: { config.setCustomEndpoint($0) }
                        )
                    )
                    .font(.caption.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                }

                Section("Đóng gói IPA & Bộ nhớ") {
                    Toggle(
                        "Nén ZLIB khi đóng gói IPA",
                        isOn: Binding(
                            get: { workspace.compressOnExport },
                            set: { workspace.setCompressOnExport($0) }
                        )
                    )

                    LabeledContent("Bộ nhớ đệm tệp đính kèm", value: cacheSizeText)

                    Button("Dọn bộ nhớ đệm tệp đính kèm") {
                        AttachmentProcessor.clearAllCache()
                        refreshCacheSize()
                        Haptics.light()
                        workspace.showToast("Đã dọn bộ nhớ đệm tệp đính kèm")
                    }

                    Button("Dọn kho IPA đã xuất (\(workspace.exportedIPAs.count) tệp)", role: .destructive) {
                        workspace.clearExportedIPAs()
                    }
                    .disabled(workspace.exportedIPAs.isEmpty)

                    Button("Xóa toàn bộ lịch sử chat (\(chat.sessionSummaries.count) phiên)", role: .destructive) {
                        chat.deleteAllSavedSessions()
                    }
                    .disabled(chat.sessionSummaries.isEmpty && chat.messages.isEmpty)

                    Button("Xóa thư mục giải nén IPA tạm", role: .destructive) {
                        workspace.clearWorkspace()
                    }
                }
            }
            .navigationTitle("AI API & Cài đặt")
            .onAppear {
                refreshCacheSize()
                workspace.refreshExportedIPAs()
            }
        }
    }

    private func refreshCacheSize() {
        Task {
            let bytes = await Task.detached(priority: .utility) {
                AttachmentProcessor.cacheSizeBytes()
            }.value
            cacheSizeText = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }
    }

    @ViewBuilder
    private func providerStatusView(for provider: AIProvider) -> some View {
        switch config.validationState(for: provider) {
        case .empty:
            if config.selectedProvider == provider {
                Text("Đang chọn")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tint)
            }
        case .scanning:
            ProgressView().controlSize(.mini)
        case .valid(let count, _):
            Text("\(count) model")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.green)
        case .invalid:
            Text("Key lỗi")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.red)
        }
    }
}

// MARK: - Root ContentView (v7.1 — Liquid Glass TabView, Global Certificate Gate & @Observable Stores)
struct ContentView: View {
    @State private var workspaceStore: IPAWorkspaceStore
    @State private var apiConfigStore: APIConfigStore
    @State private var certificateStore: CertificateStore
    @State private var chatStore: AIChatStore
    @State private var selectedTab: Int = 0

    init() {
        let ws = IPAWorkspaceStore()
        let api = APIConfigStore()
        let certs = CertificateStore()
        certs.onNotifyToast = { [weak ws] text, isError in
            ws?.showToast(text, isError: isError)
        }
        let chat = AIChatStore(workspace: ws, config: api)
        _workspaceStore = State(initialValue: ws)
        _apiConfigStore = State(initialValue: api)
        _certificateStore = State(initialValue: certs)
        _chatStore = State(initialValue: chat)
    }

    var body: some View {
        ZStack {
            TabView(selection: $selectedTab) {
                Tab("IPA", systemImage: "shippingbox.fill", value: 0) {
                    IPAOverviewTab(
                        store: workspaceStore,
                        certs: certificateStore
                    )
                }

                Tab("AI Studio", systemImage: "sparkles", value: 1) {
                    AIStudioTab(
                        workspace: workspaceStore,
                        config: apiConfigStore,
                        chat: chatStore,
                        certs: certificateStore
                    )
                }

                Tab("Tệp IPA", systemImage: "folder.fill", value: 2) {
                    FileExplorerTab(store: workspaceStore)
                }

                Tab("AI API", systemImage: "cpu", value: 3) {
                    APISettingsTab(
                        workspace: workspaceStore,
                        config: apiConfigStore,
                        chat: chatStore,
                        certs: certificateStore
                    )
                }
            }
            .tabBarMinimizeBehavior(.onScrollDown)

            if workspaceStore.isBusy {
                ZStack {
                    Color.black.opacity(0.28)
                        .ignoresSafeArea()

                    VStack(spacing: 12) {
                        ProgressView(value: workspaceStore.busyProgress)
                            .progressViewStyle(.linear)
                            .frame(width: 220)
                        Text(workspaceStore.busyTitle)
                            .font(.headline)
                        Text(workspaceStore.busyDetail)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(maxWidth: 240)
                    }
                    .padding(24)
                    .glassEffect(.regular, in: .rect(cornerRadius: 28))
                }
                .transition(.opacity)
            }
        }
        .sheet(isPresented: Bindable(certificateStore).showCertificateGateSheet) {
            CertificateGateSheet(certs: certificateStore)
        }
        .overlay(alignment: .top) {
            if let toast = workspaceStore.toast {
                HStack(spacing: 8) {
                    Image(systemName: toast.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(toast.isError ? Color.red : Color.green)
                    Text(toast.text)
                        .font(.caption.weight(.semibold))
                        .lineLimit(2)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(.regular.tint((toast.isError ? Color.red : Color.green).opacity(0.18)), in: .capsule)
                .padding(.top, 8)
                .padding(.horizontal, 20)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: workspaceStore.isBusy)
        .animation(.snappy, value: workspaceStore.toast)
        .alert("TueeHub IPA Studio", isPresented: Binding(
            get: { workspaceStore.alertMessage != nil },
            set: { if !$0 { workspaceStore.alertMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(workspaceStore.alertMessage ?? "")
        }
        .onOpenURL { url in
            let ext = url.pathExtension.lowercased()
            if ext == "ipa" {
                selectedTab = 0
                workspaceStore.importIPA(from: url)
            } else if ext == "p12" || ext == "mobileprovision" {
                certificateStore.openCertificateManager()
                workspaceStore.showToast("Mở kho chứng chỉ để nhập \(url.lastPathComponent)")
            } else {
                selectedTab = 1
                chatStore.importAttachments(from: [url])
            }
        }
    }
}
// === HẾT PHẦN 5/5 — HOÀN TẤT TUEEHUB IPA STUDIO v7.1 ===
