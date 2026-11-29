// ============================================================================
// TUEEHUB IPA STUDIO v8.2 — MINIMALIST UI EDITION (ZERO-BLOAT + ANTI-404/429)
// (XÓA CODE CŨ, DÁN TOÀN BỘ VÀO Sources/ContentView.swift)
// Bao gồm: Giao diện Tối giản Tinh tế v8.2 (Fix toàn bộ nút phình), AI Failover 404/429,
// Repo Hub, Tải Resumable, Giải nén .DEB + Kho Tweak, Soi sâu Mach-O/ObjC/Hex,
// Kiểm toán Bảo mật, Sửa Cây Plist, Entitlements/X.509, Đa Workspace, PlugIns & Mod Recipes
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
            let parsedRange = Self.parseByteRange(from: reqText, fileSize: size)

            if let range = parsedRange, size > 0 {
                let length = range.end - range.start + 1
                let header = """
                HTTP/1.1 206 Partial Content\r
                Content-Type: application/octet-stream\r
                Content-Disposition: attachment; filename="app.ipa"\r
                Accept-Ranges: bytes\r
                Content-Range: bytes \(range.start)-\(range.end)/\(size)\r
                Content-Length: \(length)\r
                Connection: close\r
                \r\n
                """
                connection.send(content: Data(header.utf8), completion: .contentProcessed { err in
                    guard err == nil, !isHead, let handle = try? FileHandle(forReadingFrom: fileURL) else {
                        connection.cancel()
                        return
                    }
                    do {
                        try handle.seek(toOffset: UInt64(range.start))
                        self.streamFile(handle: handle, remaining: length, to: connection)
                    } catch {
                        try? handle.close()
                        connection.cancel()
                    }
                })
                return
            }

            let header = """
            HTTP/1.1 200 OK\r
            Content-Type: application/octet-stream\r
            Content-Disposition: attachment; filename="app.ipa"\r
            Accept-Ranges: bytes\r
            Content-Length: \(size)\r
            Connection: close\r
            \r\n
            """

            connection.send(content: Data(header.utf8), completion: .contentProcessed { err in
                guard err == nil, !isHead, let handle = try? FileHandle(forReadingFrom: fileURL) else {
                    connection.cancel()
                    return
                }
                self.streamFile(handle: handle, remaining: size, to: connection)
            })
        }
    }

    private static func parseByteRange(from requestText: String, fileSize: Int64) -> (start: Int64, end: Int64)? {
        guard fileSize > 0 else { return nil }
        for line in requestText.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            guard lower.hasPrefix("range:") else { continue }
            guard let bytesIdx = lower.range(of: "bytes=") else { continue }
            let spec = String(line[bytesIdx.upperBound...])
                .components(separatedBy: ",").first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            guard bounds.count == 2 else { continue }
            let startStr = String(bounds[0]).trimmingCharacters(in: .whitespaces)
            let endStr = String(bounds[1]).trimmingCharacters(in: .whitespaces)

            if startStr.isEmpty, let suffix = Int64(endStr), suffix > 0 {
                let s = max(0, fileSize - suffix)
                return (s, fileSize - 1)
            }
            if let s = Int64(startStr), s >= 0, s < fileSize {
                let e = min(fileSize - 1, Int64(endStr) ?? (fileSize - 1))
                if e >= s { return (s, e) }
            }
        }
        return nil
    }

    private func streamFile(handle: FileHandle, remaining: Int64, to connection: NWConnection) {
        if remaining <= 0 {
            try? handle.close()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        let toRead = Int(min(remaining, 262_144))
        let chunk = (try? handle.read(upToCount: toRead)) ?? Data()
        if chunk.isEmpty {
            try? handle.close()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        let nextRemaining = remaining - Int64(chunk.count)
        connection.send(content: chunk, completion: .contentProcessed { [weak self] err in
            if err != nil {
                try? handle.close()
                connection.cancel()
                return
            }
            self?.streamFile(handle: handle, remaining: nextRemaining, to: connection)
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
        embedProvision: Bool,
        entitlementsPath: String = ""
    ) async throws {
        #if canImport(ZsignSwift) || canImport(Zsign)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let _ = Zsign.sign(
                appPath: appBundleURL.path,
                provisionPath: provisionURL.path,
                p12Path: p12URL.path,
                p12Password: password,
                entitlementsPath: entitlementsPath,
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
            return [
                "gemini-2.5-flash",
                "gemini-2.5-flash-lite",
                "gemini-2.0-flash",
                "gemini-2.5-pro",
                "gemini-2.0-flash-lite"
            ]
        case .openrouter:
            return [
                "openrouter/free",
                "meta-llama/llama-3.3-70b-instruct:free",
                "google/gemma-3-27b-it:free",
                "mistralai/mistral-small-3.1-24b-instruct:free",
                "qwen/qwen3-coder:free",
                "google/gemini-2.5-flash"
            ]
        case .groq:
            return [
                "llama-3.3-70b-versatile",
                "llama-3.1-8b-instant",
                "meta-llama/llama-4-scout-17b-16e-instruct",
                "qwen/qwen3-32b"
            ]
        case .openai:
            return ["gpt-4.1-mini", "gpt-4o-mini", "gpt-4.1", "gpt-4o", "o4-mini"]
        case .claude:
            return ["claude-sonnet-4-20250514", "claude-3-5-haiku-latest", "claude-3-7-sonnet-latest"]
        case .deepseek:
            return ["deepseek-chat", "deepseek-reasoner"]
        case .grok:
            return ["grok-3-mini", "grok-3", "grok-3-mini-fast"]
        case .custom:
            return ["gpt-4o-mini", "gpt-4o", "gemini-2.5-flash"]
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

struct AIPatchAction: Codable, Identifiable, Hashable, Sendable {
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
        case "sync_plugins_bundle_id": return "Đồng bộ Bundle ID PlugIns khớp App chính"
        case "strip_localizations": return "Xóa gói ngôn ngữ thừa (.lproj)"
        case "remove_dylib_load": return "Gỡ lệnh load Dylib: \(path ?? "?")"
        case "rewrite_dylib_path": return "Đổi đường dẫn Dylib: \(find ?? "?") → \(replace ?? "?")"
        default: return note ?? type
        }
    }
}

struct AIPatchEnvelope: Codable, Hashable, Sendable {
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

// MARK: - Anti-404/429 Smart Model Health Tracker & Failover Models (v8.1)
struct AIHTTPFailure: Error, LocalizedError, Sendable {
    let statusCode: Int
    let provider: AIProvider
    let model: String
    let serverMessage: String
    let retryAfterSeconds: Double?
    let isZeroQuota: Bool
    let isContextTooLarge: Bool
    let isOpenRouterPrivacyBlock: Bool

    var errorDescription: String? {
        let shortServer = serverMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let detailSuffix = shortServer.isEmpty ? "" : "\nChi tiết máy chủ: \(String(shortServer.prefix(240)))"

        switch statusCode {
        case 401:
            return "API Key của \(provider.rawValue) không hợp lệ hoặc đã bị thu hồi (401).\(detailSuffix)"
        case 403:
            if shortServer.localizedCaseInsensitiveContains("aiplatform.googleapis.com")
                || shortServer.localizedCaseInsensitiveContains("PERMISSION_DENIED") {
                return "Dự án Google Cloud chưa bật Vertex AI API (403). Hãy đổi Cổng Gemini sang AI Studio hoặc dùng key từ aistudio.google.com."
            }
            return "API Key không có quyền truy cập model \"\(model)\" (403).\(detailSuffix)"
        case 404:
            if isOpenRouterPrivacyBlock {
                return "OpenRouter chặn model miễn phí do cài đặt quyền riêng tư (404). Hãy vào openrouter.ai/settings/privacy và bật mục \"Free model publication\" rồi thử lại."
            }
            return "Model \"\(model)\" không tồn tại hoặc đã bị gỡ trên \(provider.rawValue) (404). Hãy bấm \"Tự tìm & Test model chạy được\" trong mục Chọn Model.\(detailSuffix)"
        case 429:
            if isZeroQuota {
                return "Key \(provider.rawValue) hiện có hạn mức = 0 hoặc đã hết lượt miễn phí hôm nay cho \"\(model)\" (429). Hãy đổi sang model khác (vd: flash-lite / openrouter/free) hoặc thêm key Groq/OpenRouter.\(detailSuffix)"
            }
            if isContextTooLarge {
                return "Nội dung gửi vượt giới hạn token/phút (TPM) của \"\(model)\" (429). Hãy chuyển sang chế độ Nhanh hoặc mở phiên chat mới.\(detailSuffix)"
            }
            if let wait = retryAfterSeconds, wait > 0 {
                return "Máy chủ \(provider.rawValue) báo giới hạn tốc độ (429) — cần chờ khoảng \(Int(ceil(wait))) giây hoặc chuyển sang model/nhà cung cấp khác.\(detailSuffix)"
            }
            return "Vượt giới hạn tốc độ / hết hạn mức trên \(provider.rawValue) (429). Đã thử chuyển các model dự phòng nhưng tất cả đều đang bận.\(detailSuffix)"
        case 500...599:
            return "Máy chủ \(provider.rawValue) đang quá tải (\(statusCode)). Hãy bấm Thử lại sau vài giây.\(detailSuffix)"
        default:
            return "Lỗi API \(provider.rawValue) (\(statusCode)):\(detailSuffix.isEmpty ? " Không rõ nguyên nhân." : detailSuffix)"
        }
    }
}

actor ModelHealthTracker {
    static let shared = ModelHealthTracker()

    private var deadUntil: [String: Date] = [:]
    private var cooldownUntil: [String: Date] = [:]

    private func key(_ provider: AIProvider, _ model: String) -> String {
        "\(provider.rawValue)|\(model.lowercased())"
    }

    func markDead(provider: AIProvider, model: String, durationSeconds: TimeInterval = 1800) {
        deadUntil[key(provider, model)] = Date().addingTimeInterval(durationSeconds)
    }

    func markRateLimited(provider: AIProvider, model: String, durationSeconds: TimeInterval = 45) {
        let clamped = min(max(durationSeconds, 15), 300)
        cooldownUntil[key(provider, model)] = Date().addingTimeInterval(clamped)
    }

    func markHealthy(provider: AIProvider, model: String) {
        let k = key(provider, model)
        deadUntil.removeValue(forKey: k)
        cooldownUntil.removeValue(forKey: k)
    }

    func isAvailable(provider: AIProvider, model: String) -> Bool {
        let k = key(provider, model)
        let now = Date()
        if let dead = deadUntil[k], dead > now { return false }
        if let cd = cooldownUntil[k], cd > now { return false }
        return true
    }

    func isMarkedDead(provider: AIProvider, model: String) -> Bool {
        let k = key(provider, model)
        if let dead = deadUntil[k], dead > Date() { return true }
        return false
    }

    func reset(provider: AIProvider) {
        let prefix = "\(provider.rawValue)|"
        deadUntil = deadUntil.filter { !$0.key.hasPrefix(prefix) }
        cooldownUntil = cooldownUntil.filter { !$0.key.hasPrefix(prefix) }
    }

    func resetAll() {
        deadUntil.removeAll()
        cooldownUntil.removeAll()
    }
}

struct AIBackupProviderTarget: Sendable {
    let provider: AIProvider
    let apiKey: String
    let models: [String]
}

struct AISendResult: Sendable {
    let text: String
    let usedProvider: AIProvider
    let usedModel: String
    let wasFallback: Bool
    let primaryWasDead404: Bool
    let refreshedScan: ModelScanResult?
}

struct AIProbeResult: Sendable {
    let fastModel: String
    let deepModel: String
    let scannedModels: [String]
    let endpointNote: String?
}

// MARK: - High-Speed Resilient AI Networking Client v8.1 (Auto-Failover 404/429 + Context Compaction + Live Probe)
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
        cfg.timeoutIntervalForRequest = 14
        cfg.timeoutIntervalForResource = 25
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private static func isNetworkRetryable(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let httpErr = error as? AIHTTPFailure {
            return (500...599).contains(httpErr.statusCode)
        }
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
        return (500...599).contains(ns.code)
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

    private static func compactContext(systemPrompt: String, history: [AIChatTurn]) -> (String, [AIChatTurn]) {
        let shortSys = systemPrompt.count > 3200
            ? String(systemPrompt.prefix(3200)) + "\n[Đã rút gọn ngữ cảnh để tránh vượt giới hạn token/phút]"
            : systemPrompt
        let trimmedHistory = Array(history.suffix(4)).map { turn in
            let shortText = turn.text.count > 6000
                ? String(turn.text.prefix(6000)) + "\n[...đã rút gọn...]"
                : turn.text
            return AIChatTurn(isUser: turn.isUser, text: shortText, images: turn.images)
        }
        return (shortSys, trimmedHistory)
    }

    static func normalizeModelName(_ raw: String, provider: AIProvider) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if provider == .gemini {
            for prefix in ["publishers/google/models/", "models/"] {
                if s.hasPrefix(prefix) {
                    s = String(s.dropFirst(prefix.count))
                }
            }
        }
        return s
    }

    private static func buildCandidateQueue(
        primary: String,
        pool: [String],
        provider: AIProvider,
        autoFallback: Bool
    ) async -> [String] {
        let normPrimary = normalizeModelName(primary, provider: provider)
        var unique: [String] = []
        func addIfMissing(_ raw: String) {
            let norm = normalizeModelName(raw, provider: provider)
            guard !norm.isEmpty, !unique.contains(norm) else { return }
            unique.append(norm)
        }

        addIfMissing(normPrimary)
        if autoFallback {
            // Đưa các model ổn định & hạn mức cao lên đầu hàng dự phòng
            if provider == .openrouter {
                addIfMissing("openrouter/free")
            }
            for m in provider.presetModels { addIfMissing(m) }
            for m in pool { addIfMissing(m) }
        }

        guard autoFallback, unique.count > 1 else {
            return Array(unique.prefix(1))
        }

        // Tách model khỏe mạnh (không đang cooldown/404) lên trước
        var healthy: [String] = []
        var cooling: [String] = []
        for m in unique {
            if await ModelHealthTracker.shared.isAvailable(provider: provider, model: m) {
                healthy.append(m)
            } else if !(await ModelHealthTracker.shared.isMarkedDead(provider: provider, model: m)) {
                cooling.append(m)
            }
        }

        let ordered = healthy + cooling
        if ordered.isEmpty {
            return Array(unique.prefix(4))
        }
        return Array(ordered.prefix(6))
    }

    /// Gửi yêu cầu AI thông minh: Tự phát hiện 404 -> đổi model / quét lại live; Tự phát hiện 429 -> chờ Retry-After / nén ngữ cảnh / tự đổi model hoặc nhà cung cấp dự phòng
    static func sendSmart(
        provider: AIProvider,
        model: String,
        apiKey: String,
        candidateModels: [String],
        backupProviders: [AIBackupProviderTarget],
        autoFallback: Bool,
        geminiMode: GeminiEndpointMode,
        customEndpoint: String,
        depth: AIContextDepth,
        useStreaming: Bool,
        systemPrompt: String,
        history: [AIChatTurn],
        onStatusUpdate: (@Sendable (String) async -> Void)? = nil,
        onBatchChunk: @escaping @Sendable (String) async -> Void
    ) async throws -> AISendResult {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else {
            throw NSError(
                domain: "AIClient",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "Chưa gắn API Key cho \(provider.rawValue). Bấm vào nút Model phía trên để dán key."]
            )
        }

        let normalizedPrimary = normalizeModelName(model, provider: provider)
        let queue = await buildCandidateQueue(
            primary: normalizedPrimary,
            pool: candidateModels,
            provider: provider,
            autoFallback: autoFallback
        )

        var activeSysPrompt = systemPrompt
        var activeHistory = history
        var didCompactContext = false
        var didLiveRescan = false
        var refreshedScan: ModelScanResult? = nil
        var primaryWasDead404 = false
        var triedModels: Set<String> = []
        var lastError: Error?

        func tryCandidateList(
            targetProvider: AIProvider,
            targetKey: String,
            modelsToTry: [String],
            isBackupProvider: Bool
        ) async throws -> AISendResult? {
            for (idx, candidateModel) in modelsToTry.enumerated() {
                try Task.checkCancellation()
                let visitKey = "\(targetProvider.rawValue)|\(candidateModel)"
                if triedModels.contains(visitKey) { continue }
                triedModels.insert(visitKey)

                let isFallbackAttempt = isBackupProvider || candidateModel != normalizedPrimary
                if isFallbackAttempt {
                    if isBackupProvider {
                        await onStatusUpdate?("Đang chuyển sang dự phòng \(targetProvider.rawValue) (\(candidateModel))...")
                    } else {
                        await onStatusUpdate?("Đang tự chuyển sang model dự phòng: \(candidateModel)...")
                    }
                }

                // Tối đa 2 lần thử lại tại chỗ nếu mạng chập chờn hoặc là model cuối cùng bị 429 có Retry-After ngắn
                let isLastAvailableInList = (idx == modelsToTry.count - 1)
                let maxLocalRetries = isLastAvailableInList ? 2 : 1

                for localAttempt in 0...maxLocalRetries {
                    try Task.checkCancellation()
                    let coalescer = StreamChunkCoalescer(intervalMilliseconds: 55, onBatch: onBatchChunk)

                    do {
                        let fullText = try await executeSingleCall(
                            provider: targetProvider,
                            model: candidateModel,
                            apiKey: targetKey,
                            geminiMode: geminiMode,
                            customEndpoint: customEndpoint,
                            depth: depth,
                            useStreaming: useStreaming,
                            systemPrompt: activeSysPrompt,
                            history: activeHistory
                        ) { piece in
                            await coalescer.append(piece)
                        }
                        await coalescer.flushNow()
                        await ModelHealthTracker.shared.markHealthy(provider: targetProvider, model: candidateModel)
                        return AISendResult(
                            text: fullText,
                            usedProvider: targetProvider,
                            usedModel: candidateModel,
                            wasFallback: isFallbackAttempt,
                            primaryWasDead404: primaryWasDead404,
                            refreshedScan: refreshedScan
                        )
                    } catch {
                        await coalescer.clear()
                        if Task.isCancelled || error is CancellationError {
                            throw CancellationError()
                        }
                        lastError = error
                        let emitted = await coalescer.hasReceivedAnyChunk
                        if emitted {
                            // Đã stream chữ ra màn hình rồi thì không nhảy sang model khác để tránh ghép nửa câu
                            throw enrichError(error)
                        }

                        if let httpErr = error as? AIHTTPFailure {
                            // Lỗi 401/403 (sai key hoặc không có quyền) -> dừng ngay nhà cung cấp này
                            if httpErr.statusCode == 401 {
                                throw httpErr
                            }

                            // Lỗi 404 -> đánh dấu model chết và nhảy sang model tiếp theo ngay lập tức
                            if httpErr.statusCode == 404 {
                                if !isBackupProvider && candidateModel == normalizedPrimary {
                                    primaryWasDead404 = true
                                }
                                if httpErr.isOpenRouterPrivacyBlock {
                                    // Lỗi privacy OpenRouter áp cho mọi :free -> không cần lặp vô ích
                                    throw httpErr
                                }
                                await ModelHealthTracker.shared.markDead(provider: targetProvider, model: candidateModel)
                                break
                            }

                            // Lỗi 429 -> phân tích hạn mức / TPM / Retry-After
                            if httpErr.statusCode == 429 {
                                if httpErr.isContextTooLarge && !didCompactContext {
                                    didCompactContext = true
                                    let compacted = compactContext(systemPrompt: activeSysPrompt, history: activeHistory)
                                    activeSysPrompt = compacted.0
                                    activeHistory = compacted.1
                                    await onStatusUpdate?("Vượt giới hạn token (429) — đang tự rút gọn ngữ cảnh & thử lại...")
                                    try await Task.sleep(for: .milliseconds(900))
                                    continue
                                }

                                let cdSec: TimeInterval = httpErr.isZeroQuota ? 180 : (httpErr.retryAfterSeconds ?? 45)
                                await ModelHealthTracker.shared.markRateLimited(
                                    provider: targetProvider,
                                    model: candidateModel,
                                    durationSeconds: cdSec
                                )

                                // Nếu còn model dự phòng khác -> nhảy ngay không bắt người dùng chờ lâu!
                                if autoFallback && !isLastAvailableInList {
                                    break
                                }

                                // Nếu là model cuối cùng và KHÔNG phải limit: 0 -> chờ Retry-After ngắn (2s..8s) rồi thử lại
                                if !httpErr.isZeroQuota && localAttempt < maxLocalRetries {
                                    let waitSec = min(max(httpErr.retryAfterSeconds ?? Double(2 + localAttempt * 3), 2.0), 8.0)
                                    await onStatusUpdate?("Giới hạn tốc độ (429) — tự thử lại sau \(Int(ceil(waitSec)))s...")
                                    try await Task.sleep(for: .seconds(waitSec))
                                    continue
                                }
                                break
                            }

                            // Lỗi 400 / 413 do ngữ cảnh quá dài -> rút gọn rồi thử lại
                            if (httpErr.statusCode == 400 || httpErr.statusCode == 413),
                               httpErr.isContextTooLarge,
                               !didCompactContext {
                                didCompactContext = true
                                let compacted = compactContext(systemPrompt: activeSysPrompt, history: activeHistory)
                                activeSysPrompt = compacted.0
                                activeHistory = compacted.1
                                await onStatusUpdate?("Ngữ cảnh quá dài — đang rút gọn & gửi lại...")
                                continue
                            }

                            // Lỗi 5xx -> retry ngắn rồi chuyển model dự phòng
                            if (500...599).contains(httpErr.statusCode) {
                                if localAttempt < maxLocalRetries {
                                    await onStatusUpdate?("Máy chủ bận (\(httpErr.statusCode)) — đang thử lại...")
                                    try await Task.sleep(for: .seconds(1.5))
                                    continue
                                }
                                break
                            }

                            // Các lỗi 403/400 khác: nếu bật autoFallback và còn model khác -> thử tiếp model khác
                            if autoFallback && !isLastAvailableInList {
                                break
                            }
                            throw httpErr
                        } else if isNetworkRetryable(error) && localAttempt < maxLocalRetries {
                            await onStatusUpdate?("Kết nối mạng chập chờn — đang thử lại...")
                            try await Task.sleep(for: .seconds(1.5))
                            continue
                        } else {
                            throw enrichError(error)
                        }
                    }
                }
            }
            return nil
        }

        // Lượt 1: Thử trên nhà cung cấp chính với hàng đợi model thông minh
        if let firstResult = try await tryCandidateList(
            targetProvider: provider,
            targetKey: cleanKey,
            modelsToTry: queue,
            isBackupProvider: false
        ) {
            return firstResult
        }

        // Lượt 2: Nếu lỗi 404 (hoặc toàn bộ model cache thất bại) & chưa quét live -> tự quét danh sách model trực tiếp từ API!
        if autoFallback && !didLiveRescan {
            let lastCode = (lastError as? AIHTTPFailure)?.statusCode ?? 0
            if lastCode == 404 || lastCode == 429 || lastCode == 400 {
                didLiveRescan = true
                await onStatusUpdate?("Đang tự quét lại danh sách model mới nhất từ \(provider.rawValue)...")
                if let scanned = try? await scanModels(
                    provider: provider,
                    apiKey: cleanKey,
                    geminiMode: geminiMode,
                    customEndpoint: customEndpoint
                ) {
                    refreshedScan = scanned
                    var freshCandidates: [String] = [scanned.recommendedFast, scanned.recommendedDeep]
                    for m in scanned.models.prefix(5) where !freshCandidates.contains(m) {
                        freshCandidates.append(m)
                    }
                    if let rescanResult = try await tryCandidateList(
                        targetProvider: provider,
                        targetKey: cleanKey,
                        modelsToTry: freshCandidates,
                        isBackupProvider: false
                    ) {
                        return rescanResult
                    }
                }
            }
        }

        // Lượt 3: Nếu nhà cung cấp chính hết sạch hạn mức (429) hoặc không khả dụng (404/5xx), tự nhảy sang nhà cung cấp dự phòng mà người dùng đã gắn API Key
        if autoFallback && !backupProviders.isEmpty {
            let lastCode = (lastError as? AIHTTPFailure)?.statusCode ?? 0
            if lastCode == 429 || lastCode == 404 || (500...599).contains(lastCode) {
                for backup in backupProviders {
                    let backupKey = backup.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !backupKey.isEmpty else { continue }
                    let bQueue = await buildCandidateQueue(
                        primary: backup.models.first ?? backup.provider.presetModels.first ?? "",
                        pool: backup.models,
                        provider: backup.provider,
                        autoFallback: true
                    )
                    if let backupRes = try? await tryCandidateList(
                        targetProvider: backup.provider,
                        targetKey: backupKey,
                        modelsToTry: Array(bQueue.prefix(3)),
                        isBackupProvider: true
                    ) {
                        return backupRes
                    }
                }
            }
        }

        throw enrichError(lastError ?? NSError(
            domain: "AIClient",
            code: 500,
            userInfo: [NSLocalizedDescriptionKey: "Không nhận được phản hồi từ máy chủ AI."]
        ))
    }

    /// Tự quét + gửi 1 ping siêu nhẹ ("OK") để tìm chính xác model thực sự trả về HTTP 200 OK cho API Key của người dùng
    static func probeWorkingModels(
        provider: AIProvider,
        apiKey: String,
        geminiMode: GeminiEndpointMode,
        customEndpoint: String,
        onProgress: (@Sendable (String) async -> Void)? = nil
    ) async throws -> AIProbeResult {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else {
            throw NSError(domain: "AIClient", code: 401, userInfo: [NSLocalizedDescriptionKey: "Hãy dán API Key trước khi kiểm tra."])
        }

        await ModelHealthTracker.shared.reset(provider: provider)
        await onProgress?("Bước 1/2: Đang lấy danh sách model từ \(provider.rawValue)...")

        var scannedList: [String] = []
        var endpointNote: String? = nil
        var recommendedFast = provider.presetModels.first ?? ""
        var recommendedDeep = provider.presetModels.dropFirst().first ?? recommendedFast

        if let scan = try? await scanModels(
            provider: provider,
            apiKey: cleanKey,
            geminiMode: geminiMode,
            customEndpoint: customEndpoint
        ) {
            scannedList = scan.models
            endpointNote = scan.endpointNote
            recommendedFast = scan.recommendedFast
            recommendedDeep = scan.recommendedDeep
        } else {
            scannedList = provider.presetModels
        }

        var probeOrder: [String] = []
        func push(_ m: String) {
            let n = normalizeModelName(m, provider: provider)
            if !n.isEmpty && !probeOrder.contains(n) { probeOrder.append(n) }
        }
        if provider == .openrouter { push("openrouter/free") }
        push(recommendedFast)
        for p in provider.presetModels { push(p) }
        push(recommendedDeep)
        for m in scannedList.prefix(8) { push(m) }

        let pingTurns = [AIChatTurn(isUser: true, text: "Reply OK")]
        var workingModels: [String] = []
        var lastErr: Error?

        for (i, candidate) in probeOrder.prefix(6).enumerated() {
            try Task.checkCancellation()
            await onProgress?("Bước 2/2: Đang test \(i + 1)/\(min(probeOrder.count, 6)): \(candidate)...")
            do {
                let text = try await executeSingleCall(
                    provider: provider,
                    model: candidate,
                    apiKey: cleanKey,
                    geminiMode: geminiMode,
                    customEndpoint: customEndpoint,
                    depth: .fast,
                    useStreaming: false,
                    systemPrompt: "Reply with OK only.",
                    history: pingTurns,
                    maxOutputTokensOverride: 24,
                    timeoutOverride: 14
                ) { _ in }
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    await ModelHealthTracker.shared.markHealthy(provider: provider, model: candidate)
                    workingModels.append(candidate)
                    // Chỉ cần xác minh được 2 model (hoặc 1 model nếu không phải tìm thêm) là đủ nhanh
                    if workingModels.count >= 2 { break }
                }
            } catch {
                if error is CancellationError { throw error }
                lastErr = error
                if let httpErr = error as? AIHTTPFailure {
                    if httpErr.statusCode == 401 || httpErr.isOpenRouterPrivacyBlock {
                        throw httpErr
                    }
                    if httpErr.statusCode == 404 {
                        await ModelHealthTracker.shared.markDead(provider: provider, model: candidate)
                    } else if httpErr.statusCode == 429 {
                        await ModelHealthTracker.shared.markRateLimited(
                            provider: provider,
                            model: candidate,
                            durationSeconds: httpErr.isZeroQuota ? 180 : 45
                        )
                    }
                }
            }
        }

        guard let bestFast = workingModels.first else {
            throw enrichError(lastErr ?? NSError(
                domain: "AIClient",
                code: 429,
                userInfo: [NSLocalizedDescriptionKey: "Đã test \(min(probeOrder.count, 6)) model trên \(provider.rawValue) nhưng không model nào phản hồi 200 OK."]
            ))
        }

        let bestDeep = workingModels.count > 1 ? workingModels[1] : bestFast
        var mergedList = scannedList
        for w in workingModels.reversed() where !mergedList.contains(w) {
            mergedList.insert(w, at: 0)
        }
        return AIProbeResult(
            fastModel: bestFast,
            deepModel: bestDeep,
            scannedModels: mergedList,
            endpointNote: endpointNote
        )
    }

    private static func executeSingleCall(
        provider: AIProvider,
        model: String,
        apiKey: String,
        geminiMode: GeminiEndpointMode,
        customEndpoint: String,
        depth: AIContextDepth,
        useStreaming: Bool,
        systemPrompt: String,
        history: [AIChatTurn],
        maxOutputTokensOverride: Int? = nil,
        timeoutOverride: TimeInterval? = nil,
        onChunk: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        switch provider {
        case .gemini:
            return try await callGemini(
                model: model,
                apiKey: apiKey,
                mode: geminiMode,
                depth: depth,
                useStreaming: useStreaming,
                systemPrompt: systemPrompt,
                history: history,
                maxOutputTokensOverride: maxOutputTokensOverride,
                timeoutOverride: timeoutOverride,
                onChunk: onChunk
            )
        case .claude:
            return try await callClaude(
                model: model,
                apiKey: apiKey,
                depth: depth,
                useStreaming: useStreaming,
                systemPrompt: systemPrompt,
                history: history,
                maxOutputTokensOverride: maxOutputTokensOverride,
                timeoutOverride: timeoutOverride,
                onChunk: onChunk
            )
        case .openrouter, .groq, .openai, .deepseek, .grok, .custom:
            let customClean = customEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            let endpoint = (provider == .custom && !customClean.isEmpty) ? customClean : provider.defaultEndpoint
            return try await callOpenAI(
                provider: provider,
                endpoint: endpoint,
                model: model,
                apiKey: apiKey,
                depth: depth,
                useStreaming: useStreaming,
                systemPrompt: systemPrompt,
                history: history,
                maxOutputTokensOverride: maxOutputTokensOverride,
                timeoutOverride: timeoutOverride,
                onChunk: onChunk
            )
        }
    }

    private static func callGemini(
        model: String,
        apiKey: String,
        mode: GeminiEndpointMode,
        depth: AIContextDepth,
        useStreaming: Bool,
        systemPrompt: String,
        history: [AIChatTurn],
        maxOutputTokensOverride: Int? = nil,
        timeoutOverride: TimeInterval? = nil,
        onChunk: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        let cleanModel = normalizeModelName(model, provider: .gemini)
        let encodedModel = cleanModel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanModel
        let methodAction = useStreaming ? "streamGenerateContent" : "generateContent"

        let vertexBase = "https://aiplatform.googleapis.com/v1/publishers/google/models/\(encodedModel):\(methodAction)"
        let aiStudioBetaBase = "https://generativelanguage.googleapis.com/v1beta/models/\(encodedModel):\(methodAction)"
        let aiStudioV1Base = "https://generativelanguage.googleapis.com/v1/models/\(encodedModel):\(methodAction)"

        let candidateBases: [String]
        switch mode {
        case .vertex:
            candidateBases = [vertexBase]
        case .aiStudio:
            candidateBases = [aiStudioBetaBase, aiStudioV1Base]
        case .auto:
            candidateBases = apiKey.hasPrefix("AQ.")
                ? [vertexBase, aiStudioBetaBase, aiStudioV1Base]
                : [aiStudioBetaBase, aiStudioV1Base, vertexBase]
        }

        let safeHistory = sanitizeAlternatingTurns(history)
        func buildContents(foldSystemIntoFirstUser: Bool) -> [[String: Any]] {
            var folded = false
            return safeHistory.map { turn in
                var parts: [[String: Any]] = []
                var textOut = turn.text
                if foldSystemIntoFirstUser && turn.isUser && !folded && !systemPrompt.isEmpty {
                    textOut = "[Hướng dẫn hệ thống]\n\(systemPrompt)\n\n[Yêu cầu]\n\(textOut)"
                    folded = true
                }
                if !textOut.isEmpty {
                    parts.append(["text": textOut])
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
        }

        let maxTokens = maxOutputTokensOverride ?? (depth == .deep ? 4096 : 2048)
        let lowerModel = cleanModel.lowercased()
        let isGemma = lowerModel.contains("gemma")
        let supportsThinkingConfig = lowerModel.contains("2.5") || lowerModel.contains("gemini-3")

        let standardContents = buildContents(foldSystemIntoFirstUser: false)
        let foldedContents = buildContents(foldSystemIntoFirstUser: true)

        let noSysBody = try JSONSerialization.data(withJSONObject: [
            "contents": foldedContents,
            "generationConfig": [
                "temperature": depth == .deep ? 0.25 : 0.2,
                "maxOutputTokens": maxTokens
            ]
        ] as [String: Any])

        let plainBody = try JSONSerialization.data(withJSONObject: [
            "systemInstruction": ["parts": [["text": systemPrompt]]],
            "contents": standardContents,
            "generationConfig": [
                "temperature": depth == .deep ? 0.25 : 0.2,
                "maxOutputTokens": maxTokens
            ]
        ] as [String: Any])

        var bodies: [Data] = []
        if isGemma {
            // Model Gemma trên AI Studio không hỗ trợ trường systemInstruction -> gộp thẳng vào tin nhắn đầu
            bodies = [noSysBody]
        } else if depth == .fast && supportsThinkingConfig && maxOutputTokensOverride == nil {
            let fastBody = try JSONSerialization.data(withJSONObject: [
                "systemInstruction": ["parts": [["text": systemPrompt]]],
                "contents": standardContents,
                "generationConfig": [
                    "temperature": 0.2,
                    "maxOutputTokens": maxTokens,
                    "thinkingConfig": ["thinkingBudget": 0]
                ]
            ] as [String: Any])
            bodies = [fastBody, plainBody, noSysBody]
        } else {
            bodies = [plainBody, noSysBody]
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
                req.timeoutInterval = timeoutOverride ?? 35
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = payload

                do {
                    if useStreaming {
                        let (bytes, response) = try await streamSession.bytes(for: req)
                        try await validateStreamHTTP(response: response, bytes: bytes, provider: .gemini, model: cleanModel)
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
                            throw AIHTTPFailure(
                                statusCode: 500,
                                provider: .gemini,
                                model: cleanModel,
                                serverMessage: "Máy chủ Gemini không trả về nội dung.",
                                retryAfterSeconds: nil,
                                isZeroQuota: false,
                                isContextTooLarge: false,
                                isOpenRouterPrivacyBlock: false
                            )
                        }
                        return accumulated
                    } else {
                        let (data, response) = try await streamSession.data(for: req)
                        try validateDataHTTP(response: response, data: data, provider: .gemini, model: cleanModel)
                        let text = extractGeminiText(from: data) ?? ""
                        if !text.isEmpty { await onChunk(text) }
                        return text
                    }
                } catch {
                    if error is CancellationError || Task.isCancelled { throw CancellationError() }
                    lastError = error
                    let code = (error as? AIHTTPFailure)?.statusCode ?? (error as NSError).code
                    if code == 400 && bodyIdx + 1 < bodies.count { continue }
                    break
                }
            }

            let code = (lastError as? AIHTTPFailure)?.statusCode ?? (lastError as NSError?)?.code ?? 0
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
        maxOutputTokensOverride: Int? = nil,
        timeoutOverride: TimeInterval? = nil,
        onChunk: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        guard let url = URL(string: AIProvider.claude.defaultEndpoint) else {
            throw NSError(domain: "AIClient", code: 400, userInfo: [NSLocalizedDescriptionKey: "URL Claude không hợp lệ."])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutOverride ?? 35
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
            "max_tokens": maxOutputTokensOverride ?? (depth == .deep ? 4096 : 2048),
            "stream": useStreaming,
            "system": systemPrompt,
            "messages": messages
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        if useStreaming {
            let (bytes, response) = try await streamSession.bytes(for: req)
            try await validateStreamHTTP(response: response, bytes: bytes, provider: .claude, model: model)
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
            try validateDataHTTP(response: response, data: data, provider: .claude, model: model)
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
        provider: AIProvider,
        endpoint: String,
        model: String,
        apiKey: String,
        depth: AIContextDepth,
        useStreaming: Bool,
        systemPrompt: String,
        history: [AIChatTurn],
        maxOutputTokensOverride: Int? = nil,
        timeoutOverride: TimeInterval? = nil,
        onChunk: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        guard let url = URL(string: endpoint) else {
            throw NSError(domain: "AIClient", code: 400, userInfo: [NSLocalizedDescriptionKey: "Endpoint API không hợp lệ."])
        }

        let isOpenRouter = provider == .openrouter || endpoint.localizedCaseInsensitiveContains("openrouter.ai")
        let lowerModel = model.lowercased()
        let isOpenAIReasoning = provider == .openai && (lowerModel.hasPrefix("o1") || lowerModel.hasPrefix("o3") || lowerModel.hasPrefix("o4"))

        var messages: [[String: Any]] = []
        if !systemPrompt.isEmpty {
            messages.append(["role": "system", "content": systemPrompt])
        }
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

        var bodyDict: [String: Any] = [
            "model": model,
            "stream": useStreaming,
            "messages": messages
        ]
        if !isOpenAIReasoning {
            bodyDict["temperature"] = depth == .deep ? 0.25 : 0.2
        }
        if let maxTok = maxOutputTokensOverride {
            bodyDict["max_tokens"] = maxTok
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutOverride ?? 35
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if isOpenRouter {
            // Header chuẩn bắt buộc/khuyên dùng của OpenRouter để routing ổn định cho model :free
            req.setValue("https://tueehub.app", forHTTPHeaderField: "HTTP-Referer")
            req.setValue("TueeHub IPA Studio", forHTTPHeaderField: "X-Title")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: bodyDict)

        if useStreaming {
            let (bytes, response) = try await streamSession.bytes(for: req)
            try await validateStreamHTTP(response: response, bytes: bytes, provider: provider, model: model)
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
            try validateDataHTTP(response: response, data: data, provider: provider, model: model)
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
            let aiStudioBetaBase = "https://generativelanguage.googleapis.com/v1beta/models"
            let aiStudioV1Base = "https://generativelanguage.googleapis.com/v1/models"
            let candidates: [(base: String, label: String)]
            switch geminiMode {
            case .vertex: candidates = [(vertexBase, "Vertex AI")]
            case .aiStudio: candidates = [(aiStudioBetaBase, "AI Studio"), (aiStudioV1Base, "AI Studio v1")]
            case .auto:
                candidates = cleanKey.hasPrefix("AQ.")
                    ? [(vertexBase, "Vertex AI"), (aiStudioBetaBase, "AI Studio"), (aiStudioV1Base, "AI Studio v1")]
                    : [(aiStudioBetaBase, "AI Studio"), (aiStudioV1Base, "AI Studio v1"), (vertexBase, "Vertex AI")]
            }

            var lastErr: Error?
            for candidate in candidates {
                try Task.checkCancellation()
                guard var comps = URLComponents(string: candidate.base) else { continue }
                comps.queryItems = [
                    URLQueryItem(name: "pageSize", value: "100"),
                    URLQueryItem(name: "key", value: cleanKey)
                ]
                guard let url = comps.url else { continue }

                do {
                    var req = URLRequest(url: url)
                    req.timeoutInterval = 15
                    let (data, response) = try await scanSession.data(for: req)
                    try validateDataHTTP(response: response, data: data, provider: .gemini, model: "models")
                    if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let models = json["models"] as? [[String: Any]] {
                        let rawNames = models.compactMap { item -> String? in
                            guard let raw = item["name"] as? String else { return nil }
                            if let methods = item["supportedGenerationMethods"] as? [String],
                               !methods.contains("generateContent") {
                                return nil
                            }
                            return normalizeModelName(raw, provider: .gemini)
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
            if provider == .openrouter {
                req.setValue("https://tueehub.app", forHTTPHeaderField: "HTTP-Referer")
                req.setValue("TueeHub IPA Studio", forHTTPHeaderField: "X-Title")
            }
        }

        let (data, response) = try await scanSession.data(for: req)
        try validateDataHTTP(response: response, data: data, provider: provider, model: "models")

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["data"] as? [[String: Any]] else {
            throw NSError(domain: "AIClient", code: 500, userInfo: [NSLocalizedDescriptionKey: "Dữ liệu danh sách model trả về không đúng định dạng."])
        }

        var rawIDs = list.compactMap { $0["id"] as? String }
        if provider == .openrouter {
            // Đảm bảo luôn có bộ định tuyến miễn phí chính thức openrouter/free ở đầu danh sách
            if !rawIDs.contains("openrouter/free") {
                rawIDs.insert("openrouter/free", at: 0)
            }
        }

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
            "moderation", "audio", "native-audio", "realtime", "transcribe", "sora",
            "babbage", "davinci", "aqa", "lyria", "playai", "guard", "vision-preview-only",
            "speech", "image-gen", "image-generation", "video", "robotics",
            "computer-use", "deep-research", "bisection", "prompt-guard", "safeguard"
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
                if lower.contains("gemini-1.0") || lower == "gemini-pro" || lower == "gemini-pro-vision" { return false }
                if lower.contains("-image") || lower.contains("live-") { return false }
            case .claude:
                guard lower.contains("claude") else { return false }
            case .grok:
                guard lower.contains("grok") else { return false }
            case .deepseek:
                guard lower.contains("deepseek") else { return false }
            case .groq:
                if lower.contains("distil-whisper") || lower.contains("allam") { return false }
            case .openrouter, .custom:
                break
            }
            seen.insert(id)
            return true
        }

        return filtered.sorted { a, b in
            let sa = modelReliabilityScore(a, provider: provider)
            let sb = modelReliabilityScore(b, provider: provider)
            if sa != sb { return sa > sb }
            return a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    private static func modelReliabilityScore(_ id: String, provider: AIProvider) -> Int {
        let lower = id.lowercased()
        var score = modelRecencyScore(id)
        if provider == .openrouter {
            if lower == "openrouter/free" { score += 200 }
            else if lower.hasSuffix(":free") { score += 110 }
        }
        if provider == .gemini {
            if lower == "gemini-2.5-flash" { score += 140 }
            else if lower == "gemini-2.5-flash-lite" { score += 130 }
            else if lower == "gemini-2.0-flash" { score += 110 }
            else if lower == "gemini-2.5-pro" { score += 100 }
            if lower.contains("-exp") { score -= 60 }
            if lower.contains("-preview") { score -= 25 }
            if lower.contains("gemma") { score -= 15 }
        }
        if provider == .groq {
            if lower == "llama-3.3-70b-versatile" { score += 120 }
            else if lower == "llama-3.1-8b-instant" { score += 110 }
        }
        return score
    }

    private static func pickFastAndDeep(from models: [String], provider: AIProvider) -> (fast: String, deep: String) {
        let fastScore: (String) -> Int = { name in
            let l = name.lowercased()
            var score = modelReliabilityScore(name, provider: provider)
            if l.contains("flash-lite") || l.contains("nano") { score += 55 }
            if l.contains("flash") || l.contains("mini") || l.contains("haiku") || l.contains("instant") { score += 80 }
            if l.contains("8b") || l.contains("chat") { score += 35 }
            if provider == .openrouter && (l == "openrouter/free" || l.hasSuffix(":free")) { score += 100 }
            if l.contains("pro") || l.contains("opus") || l.contains("reasoner") || l.contains("r1") { score -= 35 }
            return score
        }

        let deepScore: (String) -> Int = { name in
            let l = name.lowercased()
            var score = modelReliabilityScore(name, provider: provider)
            if l.contains("opus") || l.contains("reasoner") || l.contains("r1") || l.contains("o3") || l.contains("o4") { score += 85 }
            if l.contains("pro") || l.contains("sonnet") || l.contains("gpt-5") || l.contains("gpt-4.1") || l.contains("120b") || l.contains("70b") { score += 75 }
            if l.contains("grok-4") || l.contains("grok-3") { score += 65 }
            if provider == .openrouter && l.hasSuffix(":free") { score += 70 }
            if l.contains("mini") || l.contains("nano") || l.contains("lite") || l.contains("haiku") || l.contains("8b") { score -= 25 }
            return score
        }

        let bestFast = models.max(by: { fastScore($0) < fastScore($1) }) ?? models[0]
        let bestDeep = models.max(by: { deepScore($0) < deepScore($1) }) ?? bestFast
        return (bestFast, bestDeep)
    }

    private static func modelRecencyScore(_ id: String) -> Int {
        let lower = id.lowercased()
        var score = 0
        if lower.contains("preview") { score -= 12 }
        if lower.contains("exp") { score -= 25 }
        if lower.contains("latest") { score += 10 }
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

    private static func validateStreamHTTP(
        response: URLResponse,
        bytes: URLSession.AsyncBytes,
        provider: AIProvider,
        model: String
    ) async throws {
        guard let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) else { return }
        var errText = ""
        for try await line in bytes.lines {
            errText += line
            if errText.count > 1200 { break }
        }
        throw buildHTTPFailure(http: http, rawBody: errText, provider: provider, model: model)
    }

    private static func validateDataHTTP(
        response: URLResponse,
        data: Data,
        provider: AIProvider,
        model: String
    ) throws {
        guard let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) else { return }
        let errText = String(data: data, encoding: .utf8) ?? ""
        throw buildHTTPFailure(http: http, rawBody: String(errText.prefix(1200)), provider: provider, model: model)
    }

    private static func buildHTTPFailure(
        http: HTTPURLResponse,
        rawBody: String,
        provider: AIProvider,
        model: String
    ) -> AIHTTPFailure {
        var retryAfter: Double? = nil
        if let ra = http.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
           let secs = Double(ra), secs > 0 {
            retryAfter = secs
        }

        var parsedMsg = rawBody
        if let data = rawBody.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let errDict = json["error"] as? [String: Any] {
                if let msg = errDict["message"] as? String, !msg.isEmpty {
                    parsedMsg = msg
                }
                if let meta = errDict["metadata"] as? [String: Any],
                   let rawMeta = meta["raw"] as? String, !rawMeta.isEmpty {
                    parsedMsg += " (\(rawMeta))"
                }
                // Đọc retryDelay từ Google Gemini RetryInfo JSON (vd: "12s")
                if retryAfter == nil, let details = errDict["details"] as? [[String: Any]] {
                    for d in details {
                        if let delayStr = d["retryDelay"] as? String {
                            let digits = delayStr.filter { $0.isNumber || $0 == "." }
                            if let secs = Double(digits), secs > 0 {
                                retryAfter = secs
                            }
                        }
                    }
                }
            } else if let msg = json["message"] as? String, !msg.isEmpty {
                parsedMsg = msg
            }
        }

        let lower = (parsedMsg + " " + rawBody).lowercased()
        let isZeroQuota = lower.contains("limit: 0")
            || lower.contains("quota exceeded for metric")
            || lower.contains("daily limit")
            || lower.contains("insufficient_quota")
            || lower.contains("free_tier") && lower.contains("0")
        let isContextTooLarge = lower.contains("tokens per min")
            || lower.contains("tpm")
            || lower.contains("request too large")
            || lower.contains("context_length")
            || lower.contains("maximum context")
            || lower.contains("too many tokens")
        let isOpenRouterPrivacy = provider == .openrouter
            && http.statusCode == 404
            && (lower.contains("data policy") || lower.contains("free model publication") || lower.contains("privacy"))

        return AIHTTPFailure(
            statusCode: http.statusCode,
            provider: provider,
            model: model,
            serverMessage: parsedMsg,
            retryAfterSeconds: retryAfter,
            isZeroQuota: isZeroQuota,
            isContextTooLarge: isContextTooLarge,
            isOpenRouterPrivacyBlock: isOpenRouterPrivacy
        )
    }

    private static func enrichError(_ error: Error) -> Error {
        if let httpErr = error as? AIHTTPFailure {
            return httpErr
        }
        let ns = error as NSError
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
            case "strip_localizations":
                for u in LocalizationCleaner.removableURLs(in: appBundleURL) where !urls.contains(u) {
                    urls.append(u)
                }
            case "sync_plugins_bundle_id":
                let bid = (PlistHelper.readDict(url: infoURL)?["CFBundleIdentifier"] as? String) ?? ""
                for ext in AppExtensionInspector.scanPlugIns(in: appBundleURL, mainBundleID: bid) {
                    let u = ext.url.appendingPathComponent("Info.plist")
                    if !urls.contains(u) { urls.append(u) }
                }
            case "remove_dylib_load", "rewrite_dylib_path":
                if let exec = PlistHelper.readDict(url: infoURL)?["CFBundleExecutable"] as? String {
                    let u = appBundleURL.appendingPathComponent(exec)
                    if !urls.contains(u) { urls.append(u) }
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

            case "sync_plugins_bundle_id":
                let mainBID = (PlistHelper.readDict(url: infoURL)?["CFBundleIdentifier"] as? String) ?? ""
                guard !mainBID.isEmpty else {
                    logs.append("⚠️ Không xác định được Bundle ID app chính để đồng bộ PlugIns")
                    continue
                }
                do {
                    let syncLogs = try AppExtensionInspector.syncExtensionBundleIDs(in: appBundleURL, newMainBundleID: mainBID)
                    logs.append(contentsOf: syncLogs.isEmpty ? ["• PlugIns đã đồng bộ sẵn"] : syncLogs)
                } catch {
                    logs.append("❌ Lỗi đồng bộ PlugIns: \(error.localizedDescription)")
                }

            case "strip_localizations":
                let targets = LocalizationCleaner.removableURLs(in: appBundleURL)
                var removed = 0
                for u in targets {
                    if (try? fm.removeItem(at: u)) != nil { removed += 1 }
                }
                logs.append(removed > 0 ? "✓ Đã dọn \(removed) gói ngôn ngữ .lproj thừa" : "• Không có .lproj thừa")

            case "remove_dylib_load":
                guard let targetPath = action.path,
                      let exec = PlistHelper.readDict(url: infoURL)?["CFBundleExecutable"] as? String else {
                    logs.append("⚠️ Thiếu đường dẫn dylib cho remove_dylib_load")
                    continue
                }
                let execURL = appBundleURL.appendingPathComponent(exec)
                do {
                    let n = try MachODylibManager.removeDylibLoadCommand(in: execURL, targetPath: targetPath)
                    logs.append(n > 0 ? "✓ Đã gỡ lệnh load Dylib: \(targetPath)" : "• Không tìm thấy lệnh load: \(targetPath)")
                } catch {
                    logs.append("❌ Lỗi gỡ Dylib: \(error.localizedDescription)")
                }

            case "rewrite_dylib_path":
                guard let oldP = action.find, let newP = action.replace,
                      let exec = PlistHelper.readDict(url: infoURL)?["CFBundleExecutable"] as? String else {
                    logs.append("⚠️ Thiếu find/replace cho rewrite_dylib_path")
                    continue
                }
                let execURL = appBundleURL.appendingPathComponent(exec)
                do {
                    let n = try MachODylibManager.rewriteDylibPath(in: execURL, oldPath: oldP, newPath: newP)
                    logs.append(n > 0 ? "✓ Đã đổi đường dẫn Dylib: \(oldP) → \(newP)" : "• Không tìm thấy đường dẫn: \(oldP)")
                } catch {
                    logs.append("❌ Lỗi đổi đường dẫn Dylib: \(error.localizedDescription)")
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
    var autoFallbackOnError: Bool = true
    var isProbingWorkingModel: Bool = false
    var probeStatusText: String = ""
    var verifiedModelByProvider: [AIProvider: String] = [:]

    private(set) var keyCache: [AIProvider: String] = [:]
    var scannedModelsByProvider: [AIProvider: [String]] = [:]
    var fastModelByProvider: [AIProvider: String] = [:]
    var deepModelByProvider: [AIProvider: String] = [:]
    var validationByProvider: [AIProvider: KeyValidationState] = [:]

    @ObservationIgnored var onCancelActiveChatRequest: (() -> Void)?
    @ObservationIgnored var onNotifyToast: ((String, Bool) -> Void)?
    @ObservationIgnored private var scanTasks: [AIProvider: Task<Void, Never>] = [:]
    @ObservationIgnored private var debounceTasks: [AIProvider: Task<Void, Never>] = [:]
    @ObservationIgnored private var probeTask: Task<Void, Never>?

    private let providerKey = "IPAStudio_v6_Provider"
    private let geminiModeKey = "IPAStudio_v6_GeminiMode"
    private let depthKey = "IPAStudio_v6_Depth"
    private let streamingKey = "IPAStudio_v6_Streaming"
    private let autoFallbackKey = "IPAStudio_v81_AutoFallback"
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
        if defaults.object(forKey: autoFallbackKey) != nil {
            autoFallbackOnError = defaults.bool(forKey: autoFallbackKey)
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

    func setAutoFallbackOnError(_ value: Bool) {
        autoFallbackOnError = value
        UserDefaults.standard.set(value, forKey: autoFallbackKey)
    }

    func backupProviderTargets(excluding primary: AIProvider) -> [AIBackupProviderTarget] {
        var targets: [AIBackupProviderTarget] = []
        let priorityOrder: [AIProvider] = [.groq, .openrouter, .gemini, .deepseek, .openai, .claude, .grok, .custom]
        for p in priorityOrder where p != primary {
            let k = apiKey(for: p).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !k.isEmpty else { continue }
            var models = [model(for: p, depth: contextDepth)]
            for m in availableModels(for: p) where !models.contains(m) {
                models.append(m)
            }
            targets.append(AIBackupProviderTarget(provider: p, apiKey: k, models: models))
        }
        return targets
    }

    func applyAutoHealedModel(
        _ newModel: String,
        for provider: AIProvider,
        depth: AIContextDepth,
        refreshedScan: ModelScanResult?
    ) {
        if let scan = refreshedScan, !scan.models.isEmpty {
            scannedModelsByProvider[provider] = scan.models
            persistScannedModels()
            validationByProvider[provider] = .valid(count: scan.models.count, note: scan.endpointNote)
        }
        let clean = AIClient.normalizeModelName(newModel, provider: provider)
        guard !clean.isEmpty else { return }
        verifiedModelByProvider[provider] = clean
        switch depth {
        case .fast:
            fastModelByProvider[provider] = clean
            persistModelDict(fastModelByProvider, key: fastModelsKey)
        case .deep:
            deepModelByProvider[provider] = clean
            persistModelDict(deepModelByProvider, key: deepModelsKey)
        }
    }

    func findAndVerifyWorkingModel(for provider: AIProvider) {
        let key = apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            onNotifyToast?("Hãy dán API Key của \(provider.rawValue) trước khi kiểm tra.", true)
            return
        }

        probeTask?.cancel()
        isProbingWorkingModel = true
        probeStatusText = "Đang chuẩn bị test \(provider.rawValue)..."
        let mode = geminiEndpointMode
        let customEP = customEndpoint

        probeTask = Task { [weak self] in
            do {
                let res = try await AIClient.probeWorkingModels(
                    provider: provider,
                    apiKey: key,
                    geminiMode: mode,
                    customEndpoint: customEP,
                    onProgress: { status in
                        await MainActor.run { [weak self] in
                            self?.probeStatusText = status
                        }
                    }
                )
                guard !Task.isCancelled, let self else { return }

                self.scannedModelsByProvider[provider] = res.scannedModels
                self.persistScannedModels()
                self.fastModelByProvider[provider] = res.fastModel
                self.persistModelDict(self.fastModelByProvider, key: self.fastModelsKey)
                self.deepModelByProvider[provider] = res.deepModel
                self.persistModelDict(self.deepModelByProvider, key: self.deepModelsKey)
                self.verifiedModelByProvider[provider] = res.fastModel
                self.validationByProvider[provider] = .valid(
                    count: res.scannedModels.count,
                    note: "Đã test OK: \(res.fastModel)"
                )
                self.isProbingWorkingModel = false
                self.probeStatusText = ""
                Haptics.success()
                self.onNotifyToast?("Đã tìm thấy model chạy thật: \(res.fastModel)", false)
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.isProbingWorkingModel = false
                self.probeStatusText = ""
                self.validationByProvider[provider] = .invalid(error.localizedDescription)
                Haptics.error()
                self.onNotifyToast?("Test thất bại — xem chi tiết lỗi bên trên", true)
            }
        }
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
        Task { await ModelHealthTracker.shared.reset(provider: provider) }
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
    var useCustomEntitlementsOnSign: Bool = false
    private(set) var undoStack: [UndoStep] = []

    var canUndo: Bool { !undoStack.isEmpty }
    var undoCount: Int { undoStack.count }
    var latestUndoLabel: String? { undoStack.last?.label }

    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var installBgTaskID: UIBackgroundTaskIdentifier = .invalid
    private let maxUndoSteps = 10

    private let compressKey = "IPAStudio_Compress"
    private let customEntToggleKey = "IPAStudio_v8_UseCustomEntitlements"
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

    nonisolated var customEntitlementsFileURL: URL {
        documentsDir.appendingPathComponent("CustomSignEntitlements_v8.plist")
    }

    init() {
        if UserDefaults.standard.object(forKey: compressKey) != nil {
            compressOnExport = UserDefaults.standard.bool(forKey: compressKey)
        }
        if UserDefaults.standard.object(forKey: customEntToggleKey) != nil {
            useCustomEntitlementsOnSign = UserDefaults.standard.bool(forKey: customEntToggleKey)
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

    func setUseCustomEntitlements(_ value: Bool) {
        useCustomEntitlementsOnSign = value
        UserDefaults.standard.set(value, forKey: customEntToggleKey)
    }

    func loadCustomEntitlementsXML() -> String {
        (try? String(contentsOf: customEntitlementsFileURL, encoding: .utf8)) ?? ""
    }

    func saveCustomEntitlementsXML(_ xml: String) throws {
        try Data(xml.utf8).write(to: customEntitlementsFileURL, options: .atomic)
    }

    func clearCustomEntitlementsXML() {
        try? FileManager.default.removeItem(at: customEntitlementsFileURL)
    }

    func applyLoadedProjectSummary(_ analyzed: IPAWorkspaceSummary, projectTitle: String) {
        UserDefaults.standard.set(analyzed.sourceFileName, forKey: lastSourceNameKey)
        UserDefaults.standard.set(Int(analyzed.originalIPASize), forKey: lastSourceSizeKey)
        UserDefaults.standard.set(analyzed.sha256Short, forKey: lastSourceSHAKey)
        applySummary(analyzed)
        pinnedFilesForAI = []
        scannedBinaryURLs = []
        includeBinaryURLsInAI = false
        includeEntitlementsInAI = false
        undoStack = []
        iconRefreshID = UUID()
        changeLog = ["Đã chuyển sang dự án: \(projectTitle)"]
    }

    func removeDylibLoadCommandFromMainBinary(path: String) {
        guard let sum = summary, let execURL = sum.machO?.executableURL else { return }
        let sigURL = sum.appBundleURL.appendingPathComponent("_CodeSignature")
        let backupDir = undoBackupDir
        let shortName = (path as NSString).lastPathComponent

        Task {
            do {
                let (step, removed) = try await Task.detached(priority: .userInitiated) {
                    let s = Self.createUndoStep(label: "Gỡ Dylib \(shortName)", for: [execURL, sigURL], rootBackupDir: backupDir)
                    let count = try MachODylibManager.removeDylibLoadCommand(in: execURL, targetPath: path)
                    if count > 0, FileManager.default.fileExists(atPath: sigURL.path) {
                        try? FileManager.default.removeItem(at: sigURL)
                    }
                    return (s, count)
                }.value
                if removed > 0 {
                    pushUndoStep(step)
                    changeLog.insert("✓ Đã gỡ LC_LOAD_DYLIB: \(shortName)", at: 0)
                    refreshWorkspace()
                    Haptics.medium()
                    showToast("Đã gỡ lệnh load \(shortName)")
                } else {
                    showToast("Không tìm thấy lệnh load cần gỡ", isError: true)
                }
            } catch {
                Haptics.error()
                alertMessage = "Lỗi gỡ Dylib: \(error.localizedDescription)"
            }
        }
    }

    func rewriteDylibLoadPathInMainBinary(oldPath: String, newPath: String) {
        let cleanNew = newPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sum = summary, let execURL = sum.machO?.executableURL, !cleanNew.isEmpty else { return }
        let sigURL = sum.appBundleURL.appendingPathComponent("_CodeSignature")
        let backupDir = undoBackupDir
        let shortName = (oldPath as NSString).lastPathComponent

        Task {
            do {
                let (step, count) = try await Task.detached(priority: .userInitiated) {
                    let s = Self.createUndoStep(label: "Đổi đường dẫn \(shortName)", for: [execURL, sigURL], rootBackupDir: backupDir)
                    let changed = try MachODylibManager.rewriteDylibPath(in: execURL, oldPath: oldPath, newPath: cleanNew)
                    if changed > 0, FileManager.default.fileExists(atPath: sigURL.path) {
                        try? FileManager.default.removeItem(at: sigURL)
                    }
                    return (s, changed)
                }.value
                if count > 0 {
                    pushUndoStep(step)
                    changeLog.insert("✓ Đổi Dylib: \(oldPath) → \(cleanNew)", at: 0)
                    refreshWorkspace()
                    Haptics.success()
                    showToast("Đã đổi đường dẫn Dylib")
                } else {
                    showToast("Không tìm thấy đường dẫn khớp trong Mach-O", isError: true)
                }
            } catch {
                Haptics.error()
                alertMessage = "Lỗi đổi đường dẫn Dylib: \(error.localizedDescription)"
            }
        }
    }

    func reinstallExportedIPA(_ item: ExportedIPAItem, metadata: ExportedIPAMetadata) {
        isBusy = true
        busyTitle = "Đang chuẩn bị cài \(metadata.displayName)"
        busyProgress = 0.85
        busyDetail = "Khởi chạy máy chủ nội bộ (Range 206)..."

        Task {
            do {
                let port = try await LocalIPAServer.shared.startServing(
                    ipaURL: item.url,
                    bundleID: metadata.bundleID,
                    version: metadata.version,
                    displayName: metadata.displayName
                )
                let ipaLocalURL = "http://127.0.0.1:\(port)/app.ipa"
                guard let installURL = DirectAppInstaller.buildSemiLocalITMSURL(
                    localIPAURL: ipaLocalURL,
                    bundleID: metadata.bundleID,
                    version: metadata.version,
                    displayName: metadata.displayName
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
                self.installBgTaskID = UIApplication.shared.beginBackgroundTask(withName: "LocalIPAReinstall") { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.installBgTaskID != .invalid else { return }
                        UIApplication.shared.endBackgroundTask(self.installBgTaskID)
                        self.installBgTaskID = .invalid
                    }
                }

                isBusy = false
                Haptics.success()
                showToast("Đang bật hộp thoại cài lại \(metadata.displayName)...")
                let opened = await UIApplication.shared.open(installURL)
                if !opened {
                    alertMessage = "Không mở được hộp thoại cài đặt iOS."
                }
            } catch {
                isBusy = false
                Haptics.error()
                alertMessage = "Lỗi cài lại IPA: \(error.localizedDescription)"
            }
        }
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
                busyDetail = "Soi Info.plist, Mach-O, Entitlements & Chụp mốc Diff"
                let analyzed = try await Task.detached(priority: .userInitiated) {
                    let result = try Self.analyzeWorkspace(root: destRoot, sourceName: sourceName, originalSize: originalSize, shaShort: sha)
                    IPADiffEngine.captureBaseline(appBundleURL: result.appBundleURL, workspaceRoot: destRoot)
                    return result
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
                    let customEntPath: String = (useCustomEntitlementsOnSign && FileManager.default.fileExists(atPath: customEntitlementsFileURL.path))
                        ? customEntitlementsFileURL.path
                        : ""
                    try await Task.detached(priority: .userInitiated) {
                        try await DirectAppInstaller.signOnDevice(
                            appBundleURL: appBundle,
                            p12URL: p12URL,
                            provisionURL: provURL,
                            password: pwd,
                            embedProvision: embedProvision,
                            entitlementsPath: customEntPath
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
        Bạn là chuyên gia iOS Reverse Engineering, IPA Modding và trợ lý phân tích tài liệu/mã nguồn trong TueeHub IPA Studio v8.0. Trả lời tiếng Việt ngắn gọn, rõ ràng, kỹ thuật chuẩn xác. Khi đưa mã nguồn luôn bọc bằng ```ngôn_ngữ để hiển thị đẹp.\(extraBlock)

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
            {"type": "replace_in_file", "path": "file.txt", "find": "old", "replace": "new"},
            {"type": "sync_plugins_bundle_id"},
            {"type": "strip_localizations"},
            {"type": "remove_dylib_load", "path": "@executable_path/Frameworks/Old.dylib"},
            {"type": "rewrite_dylib_path", "find": "/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate", "replace": "@rpath/CydiaSubstrate.framework/CydiaSubstrate"}
          ]
        }
        ```
        `type`: set_plist | delete_plist | patch_plist_file | delete_path | write_text_file | replace_in_file | sync_plugins_bundle_id | strip_localizations | remove_dylib_load | rewrite_dylib_path.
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

    private let pinnedSessionsKey = "IPAStudio_v8_PinnedSessions"

    var pinnedSessionIDs: Set<UUID> {
        let raw = UserDefaults.standard.stringArray(forKey: pinnedSessionsKey) ?? []
        return Set(raw.compactMap { UUID(uuidString: $0) })
    }

    func isSessionPinned(_ id: UUID) -> Bool {
        pinnedSessionIDs.contains(id)
    }

    func togglePinSession(id: UUID) {
        var set = pinnedSessionIDs
        if set.contains(id) { set.remove(id) } else { set.insert(id) }
        UserDefaults.standard.set(set.map(\.uuidString), forKey: pinnedSessionsKey)
        Haptics.selection()
    }

    func renameSession(id: UUID, to newTitle: String) {
        let clean = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if currentSessionID == id {
            currentSessionTitle = clean
            persistCurrentSession()
        } else {
            Task {
                if var loaded = await Task.detached(priority: .userInitiated, operation: {
                    ChatHistoryStorage.loadSession(id: id)
                }).value {
                    loaded.title = clean
                    ChatHistoryStorage.save(loaded)
                    refreshSessionList()
                }
            }
        }
        if let idx = sessionSummaries.firstIndex(where: { $0.id == id }) {
            let old = sessionSummaries[idx]
            sessionSummaries[idx] = ChatSessionSummary(
                id: old.id,
                title: clean,
                updatedAt: old.updatedAt,
                messageCount: old.messageCount,
                preview: old.preview
            )
        }
        Haptics.light()
    }

    func deleteSession(id: UUID) {
        ChatHistoryStorage.deleteSession(id: id)
        var set = pinnedSessionIDs
        set.remove(id)
        UserDefaults.standard.set(set.map(\.uuidString), forKey: pinnedSessionsKey)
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

                let candidatePool = self.config.availableModels(for: provider)
                let backupTargets = self.config.autoFallbackOnError
                    ? self.config.backupProviderTargets(excluding: provider)
                    : []
                let autoFallback = self.config.autoFallbackOnError

                let sendResult = try await AIClient.sendSmart(
                    provider: provider,
                    model: activeModel,
                    apiKey: key,
                    candidateModels: candidatePool,
                    backupProviders: backupTargets,
                    autoFallback: autoFallback,
                    geminiMode: mode,
                    customEndpoint: endpoint,
                    depth: depth,
                    useStreaming: streaming,
                    systemPrompt: sysPrompt,
                    history: turns,
                    onStatusUpdate: { note in
                        await MainActor.run {
                            replyMsg.statusNote = note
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

                if sendResult.wasFallback {
                    replyMsg.modelBadge = "\(sendResult.usedProvider.rawValue) • \(sendResult.usedModel) • Tự chuyển"
                    if sendResult.usedProvider == provider && sendResult.primaryWasDead404 {
                        self.config.applyAutoHealedModel(
                            sendResult.usedModel,
                            for: provider,
                            depth: depth,
                            refreshedScan: sendResult.refreshedScan
                        )
                        self.workspace.showToast("Model cũ lỗi 404 — đã tự đổi sang \(sendResult.usedModel)")
                    } else if let scan = sendResult.refreshedScan {
                        self.config.applyAutoHealedModel(
                            sendResult.usedModel,
                            for: sendResult.usedProvider,
                            depth: depth,
                            refreshedScan: scan
                        )
                    }
                } else {
                    self.config.verifiedModelByProvider[provider] = sendResult.usedModel
                }

                let finalRaw = sendResult.text.isEmpty ? replyMsg.text : sendResult.text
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

// MARK: - Minimalist UI Design System (v8.2 — Zero-Bloat Precision Controls)
struct StudioPrimaryButtonStyle: ButtonStyle {
    var tint: Color = .accentColor
    var height: CGFloat = 44
    var cornerRadius: CGFloat = 13
    var fullWidth: Bool = true
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.84)
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .frame(height: height)
            .background(
                tint.opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1.0) : 0.35),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.white.opacity(isEnabled ? 0.14 : 0.0), lineWidth: 0.5)
            }
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

struct StudioSecondaryButtonStyle: ButtonStyle {
    var height: CGFloat = 40
    var cornerRadius: CGFloat = 12
    var fullWidth: Bool = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            .minimumScaleFactor(0.84)
            .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
            .padding(.horizontal, 14)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .frame(height: height)
            .background(
                Color.primary.opacity(configuration.isPressed ? 0.11 : 0.055),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            }
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

struct StudioCompactPillButtonStyle: ButtonStyle {
    var prominent: Bool = false
    var tint: Color = .accentColor
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .foregroundStyle(prominent ? Color.white : (isEnabled ? tint : Color.secondary))
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(
                prominent
                    ? tint.opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1.0) : 0.35)
                    : tint.opacity(isEnabled ? (configuration.isPressed ? 0.18 : 0.10) : 0.05),
                in: Capsule()
            )
            .fixedSize(horizontal: true, vertical: false)
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .animation(.snappy(duration: 0.14), value: configuration.isPressed)
            .contentShape(Capsule())
    }
}

struct StudioIconCircleButtonStyle: ButtonStyle {
    var size: CGFloat = 30
    var tint: Color = .primary
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(isEnabled ? tint : Color.secondary)
            .frame(width: size, height: size)
            .background(
                Color.primary.opacity(configuration.isPressed ? 0.13 : 0.06),
                in: Circle()
            )
            .fixedSize()
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .animation(.snappy(duration: 0.14), value: configuration.isPressed)
            .contentShape(Circle())
    }
}

struct StudioMicroBadge: View {
    let text: String
    var tint: Color = .secondary

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
            .lineLimit(1)
            .foregroundStyle(tint)
            .padding(.horizontal, 7.5)
            .padding(.vertical, 2.5)
            .background(tint.opacity(0.12), in: Capsule())
    }
}

// MARK: - Markdown, Heading, Blockquote, Table & Code Block Parser (v8.0)
enum MessageContentBlock: Identifiable, Sendable {
    case text(id: Int, content: String)
    case heading(id: Int, level: Int, content: String)
    case quote(id: Int, content: String)
    case table(id: Int, headers: [String], rows: [[String]])
    case code(id: Int, language: String, content: String)

    var id: Int {
        switch self {
        case .text(let id, _): return id
        case .heading(let id, _, _): return id
        case .quote(let id, _): return id
        case .table(let id, _, _): return id
        case .code(let id, _, _): return id
        }
    }
}

enum MarkdownBlockParser {
    static func parse(_ raw: String) -> [MessageContentBlock] {
        let lines = raw.components(separatedBy: "\n")
        var blocks: [MessageContentBlock] = []
        var currentText: [String] = []
        var currentCode: [String] = []
        var currentQuote: [String] = []
        var currentLang = ""
        var inCode = false
        var nextID = 0
        var idx = 0

        func flushText() {
            let joined = currentText.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !joined.isEmpty {
                blocks.append(.text(id: nextID, content: joined))
                nextID += 1
            }
            currentText.removeAll(keepingCapacity: true)
        }

        func flushQuote() {
            let joined = currentQuote.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !joined.isEmpty {
                blocks.append(.quote(id: nextID, content: joined))
                nextID += 1
            }
            currentQuote.removeAll(keepingCapacity: true)
        }

        func flushCode() {
            let joined = currentCode.joined(separator: "\n")
            blocks.append(.code(id: nextID, language: currentLang, content: joined))
            nextID += 1
            currentCode.removeAll(keepingCapacity: true)
            currentLang = ""
        }

        func parseTableRow(_ line: String) -> [String] {
            var s = line.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("|") { s.removeFirst() }
            if s.hasSuffix("|") { s.removeLast() }
            return s.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        }

        func isTableSeparator(_ line: String) -> Bool {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.contains("-") && t.contains("|") else { return false }
            let allowed = CharacterSet(charactersIn: "|-: ")
            return t.unicodeScalars.allSatisfy { allowed.contains($0) }
        }

        while idx < lines.count {
            let line = lines[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                if inCode {
                    flushCode()
                    inCode = false
                } else {
                    flushText()
                    flushQuote()
                    currentLang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    inCode = true
                }
                idx += 1
                continue
            }

            if inCode {
                currentCode.append(line)
                idx += 1
                continue
            }

            if trimmed.contains("|"), idx + 1 < lines.count, isTableSeparator(lines[idx + 1]) {
                flushText()
                flushQuote()
                let headers = parseTableRow(trimmed)
                idx += 2
                var rows: [[String]] = []
                while idx < lines.count {
                    let rowTrim = lines[idx].trimmingCharacters(in: .whitespaces)
                    guard rowTrim.contains("|") && !rowTrim.hasPrefix("```") else { break }
                    rows.append(parseTableRow(rowTrim))
                    idx += 1
                }
                blocks.append(.table(id: nextID, headers: headers, rows: rows))
                nextID += 1
                continue
            }

            if trimmed.hasPrefix("> ") || trimmed == ">" {
                flushText()
                let body = trimmed.hasPrefix("> ") ? String(trimmed.dropFirst(2)) : ""
                currentQuote.append(body)
                idx += 1
                continue
            } else if !currentQuote.isEmpty {
                flushQuote()
            }

            if trimmed.hasPrefix("### ") {
                flushText()
                blocks.append(.heading(id: nextID, level: 3, content: String(trimmed.dropFirst(4))))
                nextID += 1
                idx += 1
                continue
            } else if trimmed.hasPrefix("## ") {
                flushText()
                blocks.append(.heading(id: nextID, level: 2, content: String(trimmed.dropFirst(3))))
                nextID += 1
                idx += 1
                continue
            } else if trimmed.hasPrefix("# ") {
                flushText()
                blocks.append(.heading(id: nextID, level: 1, content: String(trimmed.dropFirst(2))))
                nextID += 1
                idx += 1
                continue
            }

            currentText.append(line)
            idx += 1
        }

        if inCode {
            flushCode()
        } else {
            flushQuote()
            flushText()
        }

        return blocks.isEmpty ? [.text(id: 0, content: raw)] : blocks
    }
}

// MARK: - Rich Markdown + Table + Quote + Copyable Code Block Renderer (v8.0)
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

                case .heading(_, let level, let content):
                    inlineMarkdownText(content)
                        .font(level == 1 ? .headline.bold() : (level == 2 ? .subheadline.bold() : .subheadline.weight(.semibold)))
                        .textSelection(.enabled)
                        .padding(.top, 2)

                case .quote(_, let content):
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.accentColor.opacity(0.65))
                            .frame(width: 3)
                        inlineMarkdownText(content)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 8)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                case .table(_, let headers, let rows):
                    MarkdownTableCard(headers: headers, rows: rows)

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

private struct MarkdownTableCard: View {
    let headers: [String]
    let rows: [[String]]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(Array(headers.enumerated()), id: \.offset) { _, h in
                        Text(h)
                            .font(.caption.weight(.bold))
                            .frame(minWidth: 96, maxWidth: 180, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                    }
                }
                .background(Color.primary.opacity(0.06))

                ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                    Divider().opacity(0.35)
                    HStack(spacing: 0) {
                        ForEach(Array(headers.indices), id: \.self) { cIdx in
                            let cell = cIdx < row.count ? row[cIdx] : ""
                            Text(cell)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 96, maxWidth: 180, alignment: .leading)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                        }
                    }
                    .background(rIdx % 2 == 1 ? Color.primary.opacity(0.025) : Color.clear)
                }
            }
        }
        .background(Color(uiColor: .tertiarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.6)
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
    @State private var showPromptLibrary = false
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
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(.primary)
                                    .frame(width: 34, height: 34)
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular.interactive(), in: .circle)
                            .padding(.trailing, 16)
                            .padding(.bottom, 10)
                            .transition(.scale(scale: 0.75).combined(with: .opacity))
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

                        Button {
                            Haptics.light()
                            showPromptLibrary = true
                        } label: {
                            Label("Thư viện lệnh AI (Mod & Debug)", systemImage: "text.book.closed")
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
            .sheet(isPresented: $showPromptLibrary) {
                AIPromptLibrarySheet(hasOpenIPA: workspace.summary != nil) { selectedPrompt in
                    chat.sendMessage(selectedPrompt)
                }
            }
            .sheet(item: Bindable(chat).previewQuickLookItem) { item in
                QuickLookPreviewSheet(url: item.url)
                    .ignoresSafeArea()
            }
        }
    }

    private var emptyStateView: some View {
        ScrollView {
            VStack(spacing: 22) {
                Spacer(minLength: 24)

                VStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.accentColor.opacity(0.1))
                        .frame(width: 54, height: 54)
                        .overlay {
                            Image(systemName: "sparkles")
                                .font(.system(size: 24, weight: .semibold))
                                .foregroundStyle(.tint)
                        }

                    Text("AI Studio")
                        .font(.title3.weight(.semibold))

                    Text(
                        workspace.summary == nil
                        ? "Hỏi đáp, phân tích tài liệu, mã nguồn hoặc mở IPA để sửa nhanh bằng AI."
                        : "Đang gắn với \(workspace.summary?.displayName ?? "IPA") • Tạo gói patch 1 chạm."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
                }

                VStack(spacing: 0) {
                    ForEach(Array(quickPrompts.enumerated()), id: \.element.id) { idx, item in
                        Button {
                            Haptics.light()
                            chat.sendMessage(item.prompt)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: item.icon)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(item.prompt)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "arrow.up.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if idx < quickPrompts.count - 1 {
                            Divider()
                                .padding(.leading, 48)
                                .opacity(0.5)
                        }
                    }
                }
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
                }
                .padding(.horizontal, 16)

                HStack(spacing: 10) {
                    Button {
                        openFilePicker()
                    } label: {
                        Label("Đính kèm tệp", systemImage: "paperclip")
                    }
                    .buttonStyle(StudioSecondaryButtonStyle(height: 38, cornerRadius: 12, fullWidth: true))

                    Button {
                        Haptics.light()
                        chat.importFromClipboard()
                    } label: {
                        Label("Clipboard", systemImage: "doc.on.clipboard")
                    }
                    .buttonStyle(StudioSecondaryButtonStyle(height: 38, cornerRadius: 12, fullWidth: true))
                }
                .padding(.horizontal, 16)

                Spacer(minLength: 20)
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
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button(action: onOpenModelPicker) {
                    HStack(spacing: 6) {
                        if case .scanning = config.validationState(for: config.selectedProvider) {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Circle()
                                .fill(indicatorColor)
                                .frame(width: 7, height: 7)
                        }
                        Text(config.activeModel)
                            .font(.caption.weight(.medium).monospaced())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .contentTransition(.numericText())
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 11)
                    .frame(height: 32)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .capsule)
                .glassEffectID("modelPicker", in: glassNamespace)

                Spacer(minLength: 4)

                HStack(spacing: 2) {
                    ForEach(AIContextDepth.allCases) { depth in
                        let isSelected = config.contextDepth == depth
                        Button {
                            withAnimation(.snappy(duration: 0.24, extraBounce: 0.06)) {
                                config.switchDepth(depth)
                            }
                        } label: {
                            Text(depth.rawValue)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                                .padding(.horizontal, 10)
                                .frame(height: 26)
                                .background {
                                    if isSelected {
                                        Capsule()
                                            .fill(Color.accentColor.opacity(0.22))
                                            .matchedGeometryEffect(id: "depthActivePill", in: glassNamespace)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
                .glassEffect(.regular.interactive(), in: .capsule)
                .glassEffectID("depthSwitcher", in: glassNamespace)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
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
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 32, height: 32)
                        .background(Color.primary.opacity(0.07), in: Circle())
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                .fixedSize()
                .accessibilityLabel("Đính kèm tệp, ảnh hoặc dán Clipboard")

                TextField(
                    chat.pendingAttachments.isEmpty ? "Nhập yêu cầu..." : "Hỏi về \(chat.pendingAttachments.count) tệp...",
                    text: $chat.draftText,
                    axis: .vertical
                )
                .font(.subheadline)
                .lineLimit(1...5)
                .padding(.vertical, 6)
                .frame(minHeight: 32, alignment: .center)

                if chat.isAIThinking {
                    Button {
                        withAnimation(.snappy) {
                            chat.stopAI()
                        }
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background(Color.red, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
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
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background(
                                (canSend && !chat.isProcessingAttachments)
                                    ? Color.accentColor
                                    : Color.secondary.opacity(0.3),
                                in: Circle()
                            )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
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
                    }
                    .buttonStyle(StudioCompactPillButtonStyle(prominent: false, tint: .accentColor))

                    Button {
                        onCopy(message.text)
                    } label: {
                        Label("Copy lỗi", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(StudioCompactPillButtonStyle(prominent: false, tint: .secondary))
                }
            }

            // MARK: - Thẻ AI Patch v8.2 (Tối giản, nút gọn 40pt chuẩn tỉ lệ)
            if let patch = message.patch {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "wand.and.stars")
                            .font(.subheadline)
                            .foregroundStyle(Color.accentColor)
                        Text(patch.summary ?? "Gói chỉnh sửa AI (\(patch.actions.count) bước)")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(patch.actions) { act in
                            HStack(alignment: .top, spacing: 6) {
                                Text("•").foregroundStyle(.secondary)
                                Text(act.displayTitle)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    VStack(spacing: 8) {
                        Button(action: onApply) {
                            Label(
                                message.patchApplied ? "Đã áp dụng vào IPA" : "Áp dụng vào IPA",
                                systemImage: message.patchApplied ? "checkmark.circle.fill" : "bolt.fill"
                            )
                        }
                        .buttonStyle(StudioPrimaryButtonStyle(
                            tint: message.patchApplied ? Color.green : Color.indigo,
                            height: 40,
                            cornerRadius: 11
                        ))
                        .disabled(!canApplyPatch || message.patchApplied)

                        Button(action: onDirectInstall) {
                            Label(
                                hasUsableCertificate ? "Cài đặt về máy" : "Cài về máy • Chứng chỉ",
                                systemImage: hasUsableCertificate ? "arrow.down.app.fill" : "lock.shield.fill"
                            )
                        }
                        .buttonStyle(StudioPrimaryButtonStyle(tint: Color.blue, height: 40, cornerRadius: 11))
                        .disabled(!canApplyPatch)

                        HStack(spacing: 5) {
                            Image(systemName: hasUsableCertificate ? "checkmark.seal.fill" : "key.fill")
                                .font(.caption2)
                                .foregroundStyle(hasUsableCertificate ? Color.green : Color.secondary)
                            Text(
                                hasUsableCertificate
                                    ? "Chứng chỉ: \(activeCertificateName ?? "")"
                                    : "Cần .p12 + .mobileprovision để ký cài đặt"
                            )
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
                .padding(14)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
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
                                Label("Dùng chứng chỉ này & Cài ngay", systemImage: "arrow.down.app.fill")
                            }
                            .buttonStyle(StudioPrimaryButtonStyle(tint: Color.blue, height: 42, cornerRadius: 12))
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
                        HStack(spacing: 7) {
                            if certs.isValidatingImport {
                                ProgressView()
                                    .tint(.white)
                                    .controlSize(.small)
                            } else {
                                Image(systemName: certs.hasPendingInstallAction ? "arrow.down.app.fill" : "checkmark.shield.fill")
                            }
                            Text(
                                certs.isValidatingImport
                                    ? "Đang xác thực..."
                                    : (certs.hasPendingInstallAction ? "Xác thực & Cài về máy" : "Xác thực & Lưu chứng chỉ")
                            )
                        }
                    }
                    .buttonStyle(StudioPrimaryButtonStyle(tint: Color.blue, height: 42, cornerRadius: 12))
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

    @State private var searchText = ""
    @State private var renamingSession: ChatSessionSummary?
    @State private var renameText = ""

    private var displayedSessions: [ChatSessionSummary] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = q.isEmpty
            ? chat.sessionSummaries
            : chat.sessionSummaries.filter {
                $0.title.localizedCaseInsensitiveContains(q) || $0.preview.localizedCaseInsensitiveContains(q)
            }
        return filtered.sorted { a, b in
            let pa = chat.isSessionPinned(a.id)
            let pb = chat.isSessionPinned(b.id)
            if pa != pb { return pa }
            return a.updatedAt > b.updatedAt
        }
    }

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
                        ForEach(displayedSessions) { session in
                            let pinned = chat.isSessionPinned(session.id)
                            Button {
                                Task {
                                    await chat.switchToSession(id: session.id)
                                    dismiss()
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            if pinned {
                                                Image(systemName: "pin.fill")
                                                    .font(.caption2)
                                                    .foregroundStyle(Color.orange)
                                            }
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
                            .contextMenu {
                                Button {
                                    chat.togglePinSession(id: session.id)
                                } label: {
                                    Label(pinned ? "Bỏ ghim" : "Ghim lên đầu", systemImage: pinned ? "pin.slash" : "pin")
                                }
                                Button {
                                    renamingSession = session
                                    renameText = session.title
                                } label: {
                                    Label("Đổi tên phiên", systemImage: "pencil")
                                }
                                Button(role: .destructive) {
                                    chat.deleteSession(id: session.id)
                                } label: {
                                    Label("Xóa phiên", systemImage: "trash")
                                }
                            }
                            .swipeActions(edge: .leading) {
                                Button {
                                    chat.togglePinSession(id: session.id)
                                } label: {
                                    Label(pinned ? "Bỏ ghim" : "Ghim", systemImage: pinned ? "pin.slash" : "pin")
                                }
                                .tint(.orange)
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
            .searchable(text: $searchText, prompt: "Tìm cuộc trò chuyện...")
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
            .alert("Đổi tên cuộc trò chuyện", isPresented: Binding(
                get: { renamingSession != nil },
                set: { if !$0 { renamingSession = nil } }
            )) {
                TextField("Tên mới", text: $renameText)
                Button("Lưu") {
                    if let target = renamingSession {
                        chat.renameSession(id: target.id, to: renameText)
                    }
                    renamingSession = nil
                }
                Button("Hủy", role: .cancel) { renamingSession = nil }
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
                        config.findAndVerifyWorkingModel(for: activeProvider)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.shield.fill")
                                .foregroundStyle(.tint)
                            Text(
                                config.isProbingWorkingModel
                                    ? (config.probeStatusText.isEmpty ? "Đang test model..." : config.probeStatusText)
                                    : "Tự tìm & Test model chạy được"
                            )
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            Spacer(minLength: 4)
                            if config.isProbingWorkingModel { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(config.isProbingWorkingModel || isScanning || !config.hasKey(for: activeProvider))

                    Button {
                        Haptics.light()
                        config.scanModels(for: activeProvider, userInitiated: true)
                    } label: {
                        HStack {
                            Label(isScanning ? "Đang quét danh sách model..." : "Quét lại danh sách model", systemImage: "arrow.clockwise")
                            Spacer()
                            if isScanning { ProgressView() }
                        }
                    }
                    .disabled(isScanning || config.isProbingWorkingModel || !config.hasKey(for: activeProvider))

                    Toggle(
                        "Tự đổi model dự phòng khi lỗi 404 / 429",
                        isOn: Binding(
                            get: { config.autoFallbackOnError },
                            set: { config.setAutoFallbackOnError($0) }
                        )
                    )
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
                                if config.verifiedModelByProvider[activeProvider] == m {
                                    Text("OK")
                                        .font(.caption2.weight(.bold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.green.opacity(0.18), in: Capsule())
                                        .foregroundStyle(Color.green)
                                }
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
                        .buttonStyle(StudioCompactPillButtonStyle(prominent: true, tint: .accentColor))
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
    let sourceStore: IPASourceStore
    let tweakVault: TweakVaultStore
    let projectsStore: WorkspaceProjectsStore
    let recipeStore: ModRecipeStore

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
                            VStack(spacing: 14) {
                                HStack(spacing: 13) {
                                    if let img = store.appIconImage {
                                        Image(uiImage: img)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 60, height: 60)
                                            .clipShape(iconShape)
                                            .overlay(iconShape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                                            .id(store.iconRefreshID)
                                    } else {
                                        Image(systemName: "app.dashed")
                                            .font(.title2)
                                            .foregroundStyle(.secondary)
                                            .frame(width: 60, height: 60)
                                            .background(Color(uiColor: .tertiarySystemFill), in: iconShape)
                                    }

                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(sum.displayName)
                                            .font(.headline.weight(.semibold))
                                            .lineLimit(1)
                                        Text(sum.bundleID)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)

                                        HStack(spacing: 6) {
                                            StudioMicroBadge(text: "v\(sum.version)", tint: .accentColor)
                                            if let enc = sum.machO?.isEncrypted {
                                                StudioMicroBadge(
                                                    text: enc ? "FairPlay" : "Đã giải mã",
                                                    tint: enc ? .red : .green
                                                )
                                            }
                                        }
                                        .padding(.top, 1)
                                    }
                                    Spacer(minLength: 0)
                                }

                                HStack(spacing: 0) {
                                    QuickStatTile(icon: "doc", title: "Tệp", value: "\(sum.totalFilesCount)")
                                    Divider().frame(height: 26).opacity(0.5)
                                    QuickStatTile(icon: "cpu", title: "Kiến trúc", value: sum.machO?.architectures.first ?? "N/A")
                                    Divider().frame(height: 26).opacity(0.5)
                                    QuickStatTile(icon: "puzzlepiece.extension", title: "Dylib", value: "\(sum.machO?.injectedDylibs.count ?? 0)")
                                }
                                .padding(.vertical, 8)
                                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                                VStack(spacing: 8) {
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
                                        Label(
                                            certs.hasUsableCertificate ? "Cài đặt về máy" : "Cài về máy • Chứng chỉ",
                                            systemImage: certs.hasUsableCertificate ? "arrow.down.app.fill" : "lock.shield.fill"
                                        )
                                    }
                                    .buttonStyle(StudioPrimaryButtonStyle(tint: Color.blue, height: 44, cornerRadius: 13))

                                    Button {
                                        Haptics.light()
                                        certs.openCertificateManager()
                                    } label: {
                                        HStack(spacing: 5) {
                                            Image(systemName: certs.hasUsableCertificate ? "checkmark.seal.fill" : "signature")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(certs.hasUsableCertificate ? Color.green : Color.secondary)
                                            Text(
                                                certs.hasUsableCertificate
                                                    ? "\(certs.activeCertificate?.displayName ?? "") • \(certs.activeCertificate?.statusLabel ?? "")"
                                                    : "Chưa gắn chứng chỉ .p12 — Bấm để nhập"
                                            )
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            Image(systemName: "chevron.right")
                                                .font(.system(size: 9, weight: .semibold))
                                                .foregroundStyle(.tertiary)
                                        }
                                        .padding(.vertical, 2)
                                        .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 4)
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
                                    MachODeepInspectorView(store: store, binaryURL: m.executableURL)
                                } label: {
                                    LabeledContent("Soi sâu Mach-O, ObjC & Hex", value: "Mở")
                                }
                                NavigationLink {
                                    InteractiveDylibListView(store: store, machO: m)
                                } label: {
                                    LabeledContent("Thư viện Dylib", value: "\(m.injectedDylibs.count) nhúng • \(m.linkedDylibs.count) tổng")
                                }
                                NavigationLink {
                                    FrameworksManagerView(store: store)
                                } label: {
                                    LabeledContent("Quản lý Frameworks", value: "\(sum.frameworkNames.count) mục")
                                }
                                NavigationLink {
                                    IPASecurityAuditView(store: store)
                                } label: {
                                    LabeledContent("Kiểm toán Bảo mật & Quyền", value: "Quét")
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
                                VisualPlistTreeEditorView(plistURL: sum.infoPlistURL, store: store)
                            } label: {
                                Label("Sửa Info.plist dạng Cây trực quan", systemImage: "list.bullet.indent")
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

                        Section("Công cụ Mod & Mở rộng") {
                            NavigationLink {
                                TweakVaultView(tweakVault: tweakVault, workspace: store)
                            } label: {
                                LabeledContent("Kho Tweak (.deb / .dylib)", value: "\(tweakVault.tweaks.count)")
                            }

                            NavigationLink {
                                ModRecipesView(recipeStore: recipeStore, workspace: store)
                            } label: {
                                LabeledContent("Công thức Mod tự động", value: "\(recipeStore.allRecipes.count)")
                            }

                            NavigationLink {
                                AppIconStudioView(store: store)
                            } label: {
                                Label("Thiết kế App Icon & Nhãn Clone", systemImage: "paintbrush.pointed")
                            }

                            if sum.hasPlugIns {
                                NavigationLink {
                                    PlugInsManagerView(store: store)
                                } label: {
                                    LabeledContent("Quản lý PlugIns (.appex)", value: "\(sum.pluginNames.count)")
                                }
                            }

                            NavigationLink {
                                IPAStorageBreakdownView(store: store)
                            } label: {
                                Label("Phân tích Dung lượng & Thu gọn", systemImage: "chart.pie")
                            }

                            NavigationLink {
                                IPADiffViewer(store: store)
                            } label: {
                                Label("So sánh thay đổi với bản gốc (Diff)", systemImage: "arrow.left.arrow.right")
                            }

                            Button {
                                Haptics.light()
                                showDylibInjectDialog = true
                            } label: {
                                Label("Inject nhanh 1 tệp .dylib", systemImage: "syringe")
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

                        Section("Kho Nguồn, Dự án & Bản đã đóng gói") {
                            NavigationLink {
                                IPARepoHubView(sourceStore: sourceStore, workspaceStore: store)
                            } label: {
                                LabeledContent(
                                    "Kho Nguồn IPA & Tải về",
                                    value: sourceStore.activeDownloadCount > 0
                                        ? "Đang tải (\(sourceStore.activeDownloadCount))"
                                        : "\(sourceStore.sources.count) nguồn"
                                )
                            }

                            NavigationLink {
                                WorkspaceProjectsView(projectsStore: projectsStore, workspace: store)
                            } label: {
                                LabeledContent("Dự án Workspace đã lưu", value: "\(projectsStore.projects.count)")
                            }

                            NavigationLink {
                                ExportedIPAsView(store: store)
                            } label: {
                                LabeledContent("Kho IPA đã đóng gói", value: "\(store.exportedIPAs.count) tệp")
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
                    VStack(spacing: 24) {
                        Spacer(minLength: 20)

                        VStack(spacing: 10) {
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .fill(Color.primary.opacity(0.05))
                                .frame(width: 68, height: 68)
                                .overlay {
                                    Image(systemName: "shippingbox")
                                        .font(.system(size: 28, weight: .medium))
                                        .foregroundStyle(.primary)
                                }

                            Text("IPA Studio")
                                .font(.title2.weight(.semibold))

                            Text("Giải nén, chỉnh sửa Info.plist, tiêm .deb/.dylib, phân tích Mach-O & cài thẳng về máy.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 32)
                        }

                        VStack(spacing: 10) {
                            Button {
                                Haptics.light()
                                NativeFilePicker.shared.pick { urls in
                                    if let first = urls.first { store.importIPA(from: first) }
                                }
                            } label: {
                                Label("Nhập file .IPA", systemImage: "plus")
                            }
                            .buttonStyle(StudioPrimaryButtonStyle(tint: .accentColor, height: 46, cornerRadius: 14))

                            HStack(spacing: 10) {
                                NavigationLink {
                                    IPARepoHubView(sourceStore: sourceStore, workspaceStore: store)
                                } label: {
                                    Label("Kho Nguồn", systemImage: "globe")
                                }
                                .buttonStyle(StudioSecondaryButtonStyle(height: 40, cornerRadius: 12, fullWidth: true))

                                Button {
                                    Haptics.light()
                                    certs.openCertificateManager()
                                } label: {
                                    Label(
                                        certs.hasUsableCertificate ? "Chứng chỉ OK" : "Chứng chỉ",
                                        systemImage: certs.hasUsableCertificate ? "checkmark.seal.fill" : "signature"
                                    )
                                }
                                .buttonStyle(StudioSecondaryButtonStyle(height: 40, cornerRadius: 12, fullWidth: true))
                            }

                            if !projectsStore.projects.isEmpty || !store.exportedIPAs.isEmpty {
                                NavigationLink {
                                    WorkspaceProjectsView(projectsStore: projectsStore, workspace: store)
                                } label: {
                                    Label("Dự án đã lưu (\(projectsStore.projects.count))", systemImage: "square.stack.3d.up")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .padding(.top, 6)
                            }
                        }
                        .frame(maxWidth: 300)

                        Spacer(minLength: 32)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(uiColor: .systemGroupedBackground))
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
                    .buttonStyle(StudioCompactPillButtonStyle(prominent: true, tint: .accentColor))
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
    @State private var inspectingItem: ExportedIPAItem?

    var body: some View {
        List {
            if store.exportedIPAs.isEmpty {
                ContentUnavailableView(
                    "Chưa có IPA nào được xuất",
                    systemImage: "tray",
                    description: Text("Các bản .ipa bạn đóng gói sẽ được lưu lại tại đây để cài lại, mở lại hoặc chia sẻ bất cứ lúc nào.")
                )
            } else {
                ForEach(store.exportedIPAs) { item in
                    Button {
                        Haptics.light()
                        inspectingItem = item
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "shippingbox.fill")
                                .font(.title3)
                                .foregroundStyle(Color.blue)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.fileName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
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
                            }
                            .buttonStyle(StudioIconCircleButtonStyle(size: 30, tint: .accentColor))
                        }
                    }
                    .buttonStyle(.plain)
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
        .sheet(item: $inspectingItem) { item in
            ExportedIPADetailSheet(item: item, store: store)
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

    var body: some View {
        VStack(spacing: 3) {
            Text(value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 10))
                Text(title)
                    .font(.caption2)
            }
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 4)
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
            if isRoot {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        IPAContentGrepView(store: store)
                    } label: {
                        Image(systemName: "doc.text.magnifyingglass")
                    }
                    .accessibilityLabel("Tìm nội dung trong toàn bộ IPA")
                }
            }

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
    @State private var showVisualPlistEditor = false
    @State private var showStringsEditor = false
    @State private var showHexEditor = false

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
                                .buttonStyle(StudioCompactPillButtonStyle(prominent: true, tint: .accentColor))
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
                            Label("Thay ảnh từ Tệp", systemImage: "photo.badge.arrow.down")
                        }
                        .buttonStyle(StudioPrimaryButtonStyle(tint: .accentColor, height: 42, cornerRadius: 12, fullWidth: false))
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

                    if node.url.pathExtension.lowercased() == "plist" {
                        Button {
                            Haptics.light()
                            showVisualPlistEditor = true
                        } label: {
                            Label("Sửa dạng Cây Plist trực quan", systemImage: "list.bullet.indent")
                        }
                    }

                    if node.url.pathExtension.lowercased() == "strings" {
                        Button {
                            Haptics.light()
                            showStringsEditor = true
                        } label: {
                            Label("Sửa Bản dịch (.strings)", systemImage: "character.book.closed")
                        }
                    }

                    Button {
                        Haptics.light()
                        showHexEditor = true
                    } label: {
                        Label("Xem & Vá Hex (4KB/trang)", systemImage: "number.square")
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
        .navigationDestination(isPresented: $showVisualPlistEditor) {
            VisualPlistTreeEditorView(plistURL: node.url, store: store)
        }
        .navigationDestination(isPresented: $showStringsEditor) {
            StringsFileEditorView(fileURL: node.url, store: store)
        }
        .navigationDestination(isPresented: $showHexEditor) {
            StreamingHexEditorView(fileURL: node.url, title: node.name, store: store)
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

                    if let active = certs.activeCertificate {
                        NavigationLink {
                            CertCrossMatchDetailView(profile: active)
                        } label: {
                            Label("Đối chiếu X.509 (.p12 ↔ Profile)", systemImage: "checkmark.shield")
                        }
                    }

                    NavigationLink {
                        CustomEntitlementsEditorView(store: workspace, certs: certs)
                    } label: {
                        LabeledContent(
                            "Entitlements tùy chỉnh",
                            value: workspace.useCustomEntitlementsOnSign ? "Đang bật" : "Mặc định"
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

                    Toggle(
                        "Tự đổi model / nguồn dự phòng khi 404 / 429",
                        isOn: Binding(
                            get: { config.autoFallbackOnError },
                            set: { config.setAutoFallbackOnError($0) }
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
                                    }
                                    .buttonStyle(StudioIconCircleButtonStyle(size: 28, tint: .secondary))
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
    @State private var sourceStore: IPASourceStore
    @State private var tweakVaultStore: TweakVaultStore
    @State private var projectsStore: WorkspaceProjectsStore
    @State private var recipeStore: ModRecipeStore
    @State private var selectedTab: Int = 0

    init() {
        let ws = IPAWorkspaceStore()
        let api = APIConfigStore()
        let certs = CertificateStore()
        let sources = IPASourceStore()
        let tweaks = TweakVaultStore()
        let projects = WorkspaceProjectsStore()
        let recipes = ModRecipeStore()

        certs.onNotifyToast = { [weak ws] text, isError in
            ws?.showToast(text, isError: isError)
        }
        sources.onNotifyToast = { [weak ws] text, isError in
            ws?.showToast(text, isError: isError)
        }
        sources.onImportDownloadedIPA = { [weak ws] localURL in
            ws?.importIPA(from: localURL)
        }
        tweaks.onNotifyToast = { [weak ws] text, isError in
            ws?.showToast(text, isError: isError)
        }
        projects.onNotifyToast = { [weak ws] text, isError in
            ws?.showToast(text, isError: isError)
        }
        recipes.onNotifyToast = { [weak ws] text, isError in
            ws?.showToast(text, isError: isError)
        }

        let chat = AIChatStore(workspace: ws, config: api)
        _workspaceStore = State(initialValue: ws)
        _apiConfigStore = State(initialValue: api)
        _certificateStore = State(initialValue: certs)
        _chatStore = State(initialValue: chat)
        _sourceStore = State(initialValue: sources)
        _tweakVaultStore = State(initialValue: tweaks)
        _projectsStore = State(initialValue: projects)
        _recipeStore = State(initialValue: recipes)
    }

    var body: some View {
        ZStack {
            TabView(selection: $selectedTab) {
                Tab("IPA", systemImage: "shippingbox.fill", value: 0) {
                    IPAOverviewTab(
                        store: workspaceStore,
                        certs: certificateStore,
                        sourceStore: sourceStore,
                        tweakVault: tweakVaultStore,
                        projectsStore: projectsStore,
                        recipeStore: recipeStore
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
                    Color.black.opacity(0.22)
                        .ignoresSafeArea()

                    VStack(spacing: 10) {
                        HStack {
                            Text(workspaceStore.busyTitle)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text("\(Int(min(max(workspaceStore.busyProgress, 0), 1) * 100))%")
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: min(max(workspaceStore.busyProgress, 0), 1))
                            .progressViewStyle(.linear)
                        Text(workspaceStore.busyDetail)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(width: 248)
                    .padding(18)
                    .glassEffect(.regular, in: .rect(cornerRadius: 20))
                }
                .transition(.opacity)
            }
        }
        .sheet(isPresented: Bindable(certificateStore).showCertificateGateSheet) {
            CertificateGateSheet(certs: certificateStore)
        }
        .overlay(alignment: .top) {
            if let toast = workspaceStore.toast {
                HStack(spacing: 7) {
                    Image(systemName: toast.isError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(toast.isError ? Color.red : Color.green)
                    Text(toast.text)
                        .font(.caption.weight(.medium))
                        .lineLimit(2)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect(.regular.tint((toast.isError ? Color.red : Color.green).opacity(0.12)), in: .capsule)
                .padding(.top, 6)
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
            } else if ext == "deb" || ext == "dylib" {
                selectedTab = 0
                tweakVaultStore.importTweakFiles([url])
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


// ============================================================================
// TUEEHUB IPA STUDIO v8.0 — MODULE A: IPA REPO HUB (ALTSTORE / ESIGN / SCARLET)
// & RESUMABLE BACKGROUND-SAFE IPA DOWNLOAD MANAGER
// ============================================================================

// MARK: - IPA Source / Repository Models (AltStore, SideStore, Feather, ESign, Scarlet)
struct IPARepoAppVersion: Identifiable, Codable, Hashable, Sendable {
    var id: String { "\(version)_\(downloadURL)" }
    let version: String
    let date: String?
    let localizedDescription: String?
    let downloadURL: String
    let size: Int64?
    let minOSVersion: String?
    let sha256: String?

    var formattedSize: String {
        guard let size, size > 0 else { return "Chưa rõ" }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

struct IPARepoApp: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let name: String
    let bundleIdentifier: String
    let developerName: String
    let subtitle: String
    let localizedDescription: String
    let iconURL: String?
    let tintColorHex: String?
    let version: String
    let versionDate: String?
    let downloadURL: String
    let size: Int64?
    let category: String
    let sourceName: String
    let sourceURL: String
    let versions: [IPARepoAppVersion]

    var formattedSize: String {
        guard let size, size > 0 else { return "IPA" }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    var allVersions: [IPARepoAppVersion] {
        if !versions.isEmpty { return versions }
        guard !downloadURL.isEmpty else { return [] }
        return [
            IPARepoAppVersion(
                version: version,
                date: versionDate,
                localizedDescription: localizedDescription,
                downloadURL: downloadURL,
                size: size,
                minOSVersion: nil,
                sha256: nil
            )
        ]
    }
}

struct IPARepoSource: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var url: String
    var name: String
    var subtitle: String
    var identifier: String
    var iconURL: String?
    var website: String?
    var appCount: Int
    var lastUpdated: Date?
    var lastError: String?
    var isEnabled: Bool

    init(
        id: UUID = UUID(),
        url: String,
        name: String = "",
        subtitle: String = "",
        identifier: String = "",
        iconURL: String? = nil,
        website: String? = nil,
        appCount: Int = 0,
        lastUpdated: Date? = nil,
        lastError: String? = nil,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.url = url
        self.name = name
        self.subtitle = subtitle
        self.identifier = identifier
        self.iconURL = iconURL
        self.website = website
        self.appCount = appCount
        self.lastUpdated = lastUpdated
        self.lastError = lastError
        self.isEnabled = isEnabled
    }
}

struct IPARepoParseOutput: Sendable {
    let sourceName: String
    let subtitle: String
    let identifier: String
    let iconURL: String?
    let website: String?
    let apps: [IPARepoApp]
}

// MARK: - Universal AltStore / ESign / Scarlet / Feather JSON Parser
enum IPASourceParser {
    /// Giải mã chuỗi nhiều link hoặc chuỗi base64 dạng `source[...]` của ESign/Feather
    static func extractSourceURLs(from rawInput: String) -> [String] {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var candidateText = trimmed
        if trimmed.hasPrefix("source[") && trimmed.hasSuffix("]") {
            let inner = String(trimmed.dropFirst(7).dropLast(1))
            if let decoded = decodeESignSourceBlob(inner) {
                candidateText = decoded
            }
        } else if !trimmed.contains("://"), let decoded = decodeESignSourceBlob(trimmed), decoded.contains("://") {
            candidateText = decoded
        }

        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;"))
        let tokens = candidateText.components(separatedBy: separators)
        var urls: [String] = []
        var seen: Set<String> = []

        for token in tokens {
            let clean = token.trimmingCharacters(in: CharacterSet(charactersIn: "\"'<>[]()"))
            guard let parsed = URL(string: clean),
                  let scheme = parsed.scheme?.lowercased(),
                  (scheme == "https" || scheme == "http"),
                  parsed.host != nil else { continue }
            if !seen.contains(clean) {
                seen.insert(clean)
                urls.append(clean)
            }
        }
        return urls
    }

    private static func decodeESignSourceBlob(_ encoded: String) -> String? {
        let cleaned = encoded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        var padded = cleaned
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = padded.count % 4
        if remainder > 0 {
            padded += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: padded),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    /// Parse linh hoạt mọi chuẩn JSON phổ biến: AltStore v1/v2, SideStore, ESign, Scarlet, TrollApps
    static func parse(data: Data, sourceURL: String) throws -> IPARepoParseOutput {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(
                domain: "IPASourceParser",
                code: 422,
                userInfo: [NSLocalizedDescriptionKey: "Dữ liệu nguồn không phải định dạng JSON Object hợp lệ."]
            )
        }

        let fallbackHost = URL(string: sourceURL)?.host ?? "IPA Repo"
        let metaDict = (root["META"] as? [String: Any]) ?? [:]
        let repoName = firstNonEmptyString(
            root["name"] as? String,
            root["title"] as? String,
            metaDict["repoName"] as? String,
            fallbackHost
        ) ?? fallbackHost
        let repoSubtitle = firstNonEmptyString(
            root["subtitle"] as? String,
            root["description"] as? String,
            metaDict["repoDescription"] as? String
        ) ?? ""
        let repoIdentifier = firstNonEmptyString(
            root["identifier"] as? String,
            sourceURL
        ) ?? sourceURL
        let repoIcon = firstNonEmptyString(
            root["iconURL"] as? String,
            root["icon"] as? String,
            metaDict["repoIcon"] as? String
        )
        let repoWebsite = firstNonEmptyString(
            root["website"] as? String,
            root["homePage"] as? String
        )

        var parsedApps: [IPARepoApp] = []

        if let rawApps = root["apps"] as? [[String: Any]] {
            for (idx, item) in rawApps.enumerated() {
                if let app = parseSingleApp(item, index: idx, categoryOverride: nil, sourceName: repoName, sourceURL: sourceURL) {
                    parsedApps.append(app)
                }
            }
        } else {
            // Hỗ trợ cấu trúc Scarlet (các key top-level là tên danh mục chứa mảng app)
            let reservedKeys: Set<String> = ["META", "news", "userInfo", "featuredApps"]
            for (key, value) in root where !reservedKeys.contains(key) {
                if let categoryArray = value as? [[String: Any]] {
                    for (idx, item) in categoryArray.enumerated() {
                        if let app = parseSingleApp(item, index: idx, categoryOverride: key, sourceName: repoName, sourceURL: sourceURL) {
                            parsedApps.append(app)
                        }
                    }
                }
            }
        }

        let sortedApps = parsedApps.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        return IPARepoParseOutput(
            sourceName: repoName,
            subtitle: repoSubtitle,
            identifier: repoIdentifier,
            iconURL: repoIcon,
            website: repoWebsite,
            apps: sortedApps
        )
    }

    private static func parseSingleApp(
        _ dict: [String: Any],
        index: Int,
        categoryOverride: String?,
        sourceName: String,
        sourceURL: String
    ) -> IPARepoApp? {
        let name = firstNonEmptyString(
            dict["name"] as? String,
            dict["title"] as? String,
            dict["appName"] as? String
        ) ?? ""
        guard !name.isEmpty else { return nil }

        let bundleID = firstNonEmptyString(
            dict["bundleIdentifier"] as? String,
            dict["bundleID"] as? String,
            dict["bundleId"] as? String,
            dict["bundle"] as? String
        ) ?? "unknown.\(index)"

        let developer = firstNonEmptyString(
            dict["developerName"] as? String,
            dict["dev"] as? String,
            dict["author"] as? String
        ) ?? sourceName

        let subtitle = firstNonEmptyString(
            dict["subtitle"] as? String,
            dict["shortDescription"] as? String
        ) ?? ""

        let description = firstNonEmptyString(
            dict["localizedDescription"] as? String,
            dict["description"] as? String,
            dict["versionDescription"] as? String,
            subtitle
        ) ?? ""

        let iconURL = firstNonEmptyString(
            dict["iconURL"] as? String,
            dict["icon"] as? String
        )
        let tintHex = dict["tintColor"] as? String
        let category = categoryOverride
            ?? firstNonEmptyString(dict["category"] as? String, dict["type"] as? String)
            ?? "Ứng dụng"

        var versions: [IPARepoAppVersion] = []
        if let rawVersions = dict["versions"] as? [[String: Any]] {
            for v in rawVersions {
                guard let vURL = firstNonEmptyString(
                    v["downloadURL"] as? String,
                    v["down"] as? String,
                    v["url"] as? String
                ), !vURL.isEmpty else { continue }

                let vStr = firstNonEmptyString(v["version"] as? String, v["buildVersion"] as? String) ?? "1.0"
                let vDate = v["date"] as? String
                let vDesc = v["localizedDescription"] as? String
                let vSize = parseInt64(v["size"])
                let vMinOS = v["minOSVersion"] as? String
                let vSHA = v["sha256"] as? String
                versions.append(IPARepoAppVersion(
                    version: vStr,
                    date: vDate,
                    localizedDescription: vDesc,
                    downloadURL: vURL,
                    size: vSize,
                    minOSVersion: vMinOS,
                    sha256: vSHA
                ))
            }
        }

        let topDownload = firstNonEmptyString(
            dict["downloadURL"] as? String,
            dict["down"] as? String,
            dict["ipaURL"] as? String,
            dict["url"] as? String,
            versions.first?.downloadURL
        ) ?? ""
        guard !topDownload.isEmpty else { return nil }

        let topVersion = firstNonEmptyString(
            dict["version"] as? String,
            versions.first?.version
        ) ?? "1.0"
        let topDate = firstNonEmptyString(
            dict["versionDate"] as? String,
            versions.first?.date
        )
        let topSize = parseInt64(dict["size"]) ?? versions.first?.size

        let uniqueID = "\(sourceURL)|\(bundleID)|\(name)|\(index)"
        return IPARepoApp(
            id: uniqueID,
            name: name,
            bundleIdentifier: bundleID,
            developerName: developer,
            subtitle: subtitle,
            localizedDescription: description,
            iconURL: iconURL,
            tintColorHex: tintHex,
            version: topVersion,
            versionDate: topDate,
            downloadURL: topDownload,
            size: topSize,
            category: category,
            sourceName: sourceName,
            sourceURL: sourceURL,
            versions: versions
        )
    }

    private static func firstNonEmptyString(_ values: String?...) -> String? {
        for v in values {
            if let s = v?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s
            }
        }
        return nil
    }

    private static func parseInt64(_ raw: Any?) -> Int64? {
        if let i = raw as? Int64 { return i }
        if let i = raw as? Int { return Int64(i) }
        if let d = raw as? Double { return Int64(d) }
        if let s = raw as? String, let parsed = Int64(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return parsed
        }
        return nil
    }
}

// MARK: - Resumable IPA Download Task Model & Delegate
enum DownloadJobStatus: String, Sendable {
    case queued = "Đang chờ"
    case downloading = "Đang tải"
    case paused = "Tạm dừng"
    case verifying = "Đang kiểm tra"
    case completed = "Hoàn tất"
    case failed = "Lỗi tải"
}

@Observable
@MainActor
final class IPADownloadJob: Identifiable {
    let id: UUID
    let title: String
    let version: String
    let sourceURLString: String
    let expectedSHA256: String?
    let autoOpenInWorkspace: Bool

    var status: DownloadJobStatus = .queued
    var progress: Double = 0
    var downloadedBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var speedBytesPerSec: Double = 0
    var errorMessage: String?
    var savedLocalURL: URL?

    @ObservationIgnored var resumeData: Data?
    @ObservationIgnored var lastSampleTime: Date = Date()
    @ObservationIgnored var lastSampleBytes: Int64 = 0

    init(
        id: UUID = UUID(),
        title: String,
        version: String,
        sourceURLString: String,
        expectedSHA256: String? = nil,
        autoOpenInWorkspace: Bool = true
    ) {
        self.id = id
        self.title = title
        self.version = version
        self.sourceURLString = sourceURLString
        self.expectedSHA256 = expectedSHA256
        self.autoOpenInWorkspace = autoOpenInWorkspace
    }

    var formattedProgress: String {
        let dl = ByteCountFormatter.string(fromByteCount: downloadedBytes, countStyle: .file)
        if totalBytes > 0 {
            let tot = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            return "\(dl) / \(tot)"
        }
        return dl
    }

    var formattedSpeed: String {
        guard speedBytesPerSec > 1024 else { return "" }
        let spd = ByteCountFormatter.string(fromByteCount: Int64(speedBytesPerSec), countStyle: .file)
        return "\(spd)/s"
    }

    var formattedETA: String {
        guard totalBytes > downloadedBytes, speedBytesPerSec > 1024 else { return "" }
        let remainSec = Double(totalBytes - downloadedBytes) / speedBytesPerSec
        if remainSec < 60 { return "\(max(1, Int(remainSec)))s" }
        let mins = Int(remainSec) / 60
        let secs = Int(remainSec) % 60
        return "\(mins)p \(secs)s"
    }
}

private final class IPADownloadSessionProxy: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    var onProgress: ((Int, Int64, Int64) -> Void)?
    var onFinished: ((Int, URL) -> Void)?
    var onError: ((Int, Error, Data?) -> Void)?

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        onProgress?(downloadTask.taskIdentifier, totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let fm = FileManager.default
        let tempCopy = fm.temporaryDirectory.appendingPathComponent("dl_\(UUID().uuidString).ipa")
        do {
            if fm.fileExists(atPath: tempCopy.path) { try? fm.removeItem(at: tempCopy) }
            try fm.moveItem(at: location, to: tempCopy)
            onFinished?(downloadTask.taskIdentifier, tempCopy)
        } catch {
            onError?(downloadTask.taskIdentifier, error, nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let error else { return }
        let ns = error as NSError
        let resume = ns.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        onError?(task.taskIdentifier, error, resume)
    }
}

// MARK: - Store 4 (v8.0): IPA Repo Hub & Download Manager Store
@Observable
@MainActor
final class IPASourceStore {
    var sources: [IPARepoSource] = []
    var apps: [IPARepoApp] = []
    var downloads: [IPADownloadJob] = []
    var isRefreshing = false
    var refreshProgressText = ""
    var searchQuery = ""
    var selectedSourceID: UUID? = nil

    @ObservationIgnored private let proxy = IPADownloadSessionProxy()
    @ObservationIgnored private var downloadSession: URLSession!
    @ObservationIgnored private var taskMap: [Int: UUID] = [:]
    @ObservationIgnored private var activeTasks: [UUID: URLSessionDownloadTask] = [:]
    @ObservationIgnored var onImportDownloadedIPA: ((URL) -> Void)?
    @ObservationIgnored var onNotifyToast: ((String, Bool) -> Void)?

    private let fetchSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 45
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    nonisolated private static var storageDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("IPASources_v8", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated private static var sourcesFileURL: URL {
        storageDirectory.appendingPathComponent("sources.json")
    }

    nonisolated private static var cachedAppsFileURL: URL {
        storageDirectory.appendingPathComponent("cached_apps.json")
    }

    nonisolated private static var downloadsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("DownloadedIPAs_v8", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    var activeDownloadCount: Int {
        downloads.filter { $0.status == .downloading || $0.status == .queued || $0.status == .verifying }.count
    }

    var filteredApps: [IPARepoApp] {
        var list = apps
        if let srcID = selectedSourceID, let src = sources.first(where: { $0.id == srcID }) {
            list = list.filter { $0.sourceURL == src.url }
        }
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return list }
        return list.filter {
            $0.name.localizedCaseInsensitiveContains(q)
                || $0.bundleIdentifier.localizedCaseInsensitiveContains(q)
                || $0.developerName.localizedCaseInsensitiveContains(q)
                || $0.subtitle.localizedCaseInsensitiveContains(q)
                || $0.sourceName.localizedCaseInsensitiveContains(q)
        }
    }

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 1800
        cfg.httpMaximumConnectionsPerHost = 3
        self.downloadSession = URLSession(configuration: cfg, delegate: proxy, delegateQueue: nil)

        proxy.onProgress = { [weak self] taskID, written, expected in
            Task { @MainActor [weak self] in
                self?.handleDownloadProgress(taskID: taskID, written: written, expected: expected)
            }
        }
        proxy.onFinished = { [weak self] taskID, tempURL in
            Task { @MainActor [weak self] in
                self?.handleDownloadFinished(taskID: taskID, tempURL: tempURL)
            }
        }
        proxy.onError = { [weak self] taskID, error, resumeData in
            Task { @MainActor [weak self] in
                self?.handleDownloadError(taskID: taskID, error: error, resumeData: resumeData)
            }
        }

        Task { await loadPersistedState() }
    }

    private func loadPersistedState() async {
        let (loadedSources, loadedApps) = await Task.detached(priority: .utility) { () -> ([IPARepoSource], [IPARepoApp]) in
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let srcs = (try? Data(contentsOf: Self.sourcesFileURL)).flatMap {
                try? decoder.decode([IPARepoSource].self, from: $0)
            } ?? []
            let cached = (try? Data(contentsOf: Self.cachedAppsFileURL)).flatMap {
                try? decoder.decode([IPARepoApp].self, from: $0)
            } ?? []
            return (srcs, cached)
        }.value

        sources = loadedSources
        apps = loadedApps
    }

    private func persistState() {
        let srcCopy = sources
        let appsCopy = apps
        Task.detached(priority: .utility) {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            if let sData = try? encoder.encode(srcCopy) {
                try? sData.write(to: Self.sourcesFileURL, options: .atomic)
            }
            if let aData = try? encoder.encode(appsCopy) {
                try? aData.write(to: Self.cachedAppsFileURL, options: .atomic)
            }
        }
    }

    func addSources(from rawInput: String) {
        let extracted = IPASourceParser.extractSourceURLs(from: rawInput)
        guard !extracted.isEmpty else {
            Haptics.error()
            onNotifyToast?("Không tìm thấy đường dẫn https:// hợp lệ.", true)
            return
        }

        var addedCount = 0
        for url in extracted {
            if !sources.contains(where: { $0.url.caseInsensitiveCompare(url) == .orderedSame }) {
                let host = URL(string: url)?.host ?? url
                sources.append(IPARepoSource(url: url, name: host))
                addedCount += 1
            }
        }

        if addedCount > 0 {
            persistState()
            Haptics.success()
            onNotifyToast?("Đã thêm \(addedCount) nguồn IPA — đang đồng bộ...", false)
            refreshAllSources()
        } else {
            onNotifyToast?("Nguồn này đã tồn tại trong danh sách.", false)
        }
    }

    func removeSource(_ source: IPARepoSource) {
        sources.removeAll { $0.id == source.id }
        apps.removeAll { $0.sourceURL == source.url }
        if selectedSourceID == source.id { selectedSourceID = nil }
        persistState()
        Haptics.light()
        onNotifyToast?("Đã xóa nguồn \(source.name)", false)
    }

    func toggleSourceEnabled(_ sourceID: UUID) {
        guard let idx = sources.firstIndex(where: { $0.id == sourceID }) else { return }
        sources[idx].isEnabled.toggle()
        if !sources[idx].isEnabled {
            let disabledURL = sources[idx].url
            apps.removeAll { $0.sourceURL == disabledURL }
        }
        persistState()
        if sources[idx].isEnabled {
            refreshAllSources()
        }
    }

    func refreshAllSources() {
        let enabled = sources.filter(\.isEnabled)
        guard !enabled.isEmpty else {
            apps = []
            persistState()
            return
        }
        guard !isRefreshing else { return }

        isRefreshing = true
        refreshProgressText = "Đang đồng bộ \(enabled.count) nguồn..."
        let session = fetchSession

        Task {
            var aggregatedApps: [IPARepoApp] = []
            var updatedSources = sources

            for (idx, src) in enabled.enumerated() {
                refreshProgressText = "Đang tải \(idx + 1)/\(enabled.count): \(src.name)"
                guard let url = URL(string: src.url) else {
                    if let sIdx = updatedSources.firstIndex(where: { $0.id == src.id }) {
                        updatedSources[sIdx].lastError = "URL không hợp lệ"
                    }
                    continue
                }

                do {
                    var req = URLRequest(url: url)
                    req.setValue("TueeHubIPAStudio/8.0", forHTTPHeaderField: "User-Agent")
                    let (data, response) = try await session.data(for: req)
                    if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        throw NSError(
                            domain: "IPASourceStore",
                            code: http.statusCode,
                            userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
                        )
                    }
                    let parsed = try await Task.detached(priority: .userInitiated) {
                        try IPASourceParser.parse(data: data, sourceURL: src.url)
                    }.value

                    aggregatedApps.append(contentsOf: parsed.apps)
                    if let sIdx = updatedSources.firstIndex(where: { $0.id == src.id }) {
                        updatedSources[sIdx].name = parsed.sourceName
                        updatedSources[sIdx].subtitle = parsed.subtitle
                        updatedSources[sIdx].identifier = parsed.identifier
                        updatedSources[sIdx].iconURL = parsed.iconURL
                        updatedSources[sIdx].website = parsed.website
                        updatedSources[sIdx].appCount = parsed.apps.count
                        updatedSources[sIdx].lastUpdated = Date()
                        updatedSources[sIdx].lastError = nil
                    }
                } catch {
                    if let sIdx = updatedSources.firstIndex(where: { $0.id == src.id }) {
                        updatedSources[sIdx].lastError = error.localizedDescription
                    }
                }
            }

            sources = updatedSources
            apps = aggregatedApps.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            isRefreshing = false
            refreshProgressText = ""
            persistState()
            Haptics.light()
        }
    }

    // MARK: - Download Manager Actions
    func startDownload(
        title: String,
        version: String,
        urlString: String,
        expectedSHA256: String? = nil,
        autoOpenInWorkspace: Bool = true
    ) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              url.host != nil else {
            Haptics.error()
            onNotifyToast?("Đường dẫn tải .ipa không hợp lệ.", true)
            return
        }

        let job = IPADownloadJob(
            title: title.isEmpty ? (url.deletingPathExtension().lastPathComponent.isEmpty ? "App" : url.deletingPathExtension().lastPathComponent) : title,
            version: version,
            sourceURLString: trimmed,
            expectedSHA256: expectedSHA256,
            autoOpenInWorkspace: autoOpenInWorkspace
        )
        job.status = .downloading
        downloads.insert(job, at: 0)

        var req = URLRequest(url: url)
        req.setValue("TueeHubIPAStudio/8.0", forHTTPHeaderField: "User-Agent")
        let task = downloadSession.downloadTask(with: req)
        taskMap[task.taskIdentifier] = job.id
        activeTasks[job.id] = task
        task.resume()
        Haptics.light()
        onNotifyToast?("Đang tải \(job.title)...", false)
    }

    func pauseDownload(jobID: UUID) {
        guard let job = downloads.first(where: { $0.id == jobID }),
              let task = activeTasks[jobID] else { return }
        task.cancel { [weak self, weak job] resumeData in
            Task { @MainActor in
                job?.resumeData = resumeData
                job?.status = .paused
                job?.speedBytesPerSec = 0
                self?.activeTasks.removeValue(forKey: jobID)
            }
        }
        Haptics.light()
    }

    func resumeDownload(jobID: UUID) {
        guard let job = downloads.first(where: { $0.id == jobID }) else { return }
        job.errorMessage = nil
        job.status = .downloading
        job.lastSampleTime = Date()
        job.lastSampleBytes = job.downloadedBytes

        let task: URLSessionDownloadTask
        if let resume = job.resumeData {
            task = downloadSession.downloadTask(withResumeData: resume)
            job.resumeData = nil
        } else if let url = URL(string: job.sourceURLString) {
            task = downloadSession.downloadTask(with: url)
        } else {
            job.status = .failed
            job.errorMessage = "URL không hợp lệ"
            return
        }
        taskMap[task.taskIdentifier] = job.id
        activeTasks[job.id] = task
        task.resume()
        Haptics.light()
    }

    func cancelDownload(jobID: UUID) {
        activeTasks[jobID]?.cancel()
        activeTasks.removeValue(forKey: jobID)
        downloads.removeAll { $0.id == jobID }
        Haptics.light()
    }

    func clearFinishedDownloads() {
        downloads.removeAll { $0.status == .completed || $0.status == .failed }
        Haptics.light()
    }

    private func handleDownloadProgress(taskID: Int, written: Int64, expected: Int64) {
        guard let jobID = taskMap[taskID],
              let job = downloads.first(where: { $0.id == jobID }) else { return }
        job.downloadedBytes = written
        if expected > 0 {
            job.totalBytes = expected
            job.progress = min(max(Double(written) / Double(expected), 0), 1)
        }
        let now = Date()
        let dt = now.timeIntervalSince(job.lastSampleTime)
        if dt >= 0.45 {
            let deltaBytes = written - job.lastSampleBytes
            if deltaBytes >= 0 {
                job.speedBytesPerSec = Double(deltaBytes) / dt
            }
            job.lastSampleTime = now
            job.lastSampleBytes = written
        }
    }

    private func handleDownloadFinished(taskID: Int, tempURL: URL) {
        guard let jobID = taskMap.removeValue(forKey: taskID),
              let job = downloads.first(where: { $0.id == jobID }) else {
            try? FileManager.default.removeItem(at: tempURL)
            return
        }
        activeTasks.removeValue(forKey: jobID)
        job.status = .verifying
        job.progress = 1.0
        job.speedBytesPerSec = 0

        let safeTitle = job.title
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        let versionPart = job.version.isEmpty ? "" : "_v\(job.version)"
        let destURL = Self.downloadsDirectory.appendingPathComponent("\(safeTitle)\(versionPart).ipa")
        let expectedSHA = job.expectedSHA256

        Task {
            do {
                let verifiedURL = try await Task.detached(priority: .userInitiated) { () -> URL in
                    let fm = FileManager.default
                    // Kiểm tra chữ ký đầu file ZIP (PK\x03\x04)
                    let handle = try FileHandle(forReadingFrom: tempURL)
                    let header = (try? handle.read(upToCount: 4)) ?? Data()
                    try? handle.close()
                    guard header.count == 4 && header[0] == 0x50 && header[1] == 0x4B else {
                        try? fm.removeItem(at: tempURL)
                        throw NSError(
                            domain: "IPASourceStore",
                            code: 415,
                            userInfo: [NSLocalizedDescriptionKey: "Tệp tải về không phải định dạng .ipa / ZIP hợp lệ (có thể link trả về trang HTML)."]
                        )
                    }

                    if let expected = expectedSHA?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                       expected.count == 64 {
                        let actual = Self.computeFullSHA256(url: tempURL)
                        if actual != expected {
                            try? fm.removeItem(at: tempURL)
                            throw NSError(
                                domain: "IPASourceStore",
                                code: 409,
                                userInfo: [NSLocalizedDescriptionKey: "Sai mã kiểm tra SHA-256 — tệp tải về bị hỏng hoặc không khớp."]
                            )
                        }
                    }

                    if fm.fileExists(atPath: destURL.path) { try? fm.removeItem(at: destURL) }
                    try fm.moveItem(at: tempURL, to: destURL)
                    return destURL
                }.value

                job.savedLocalURL = verifiedURL
                job.status = .completed
                Haptics.success()
                onNotifyToast?("Đã tải xong \(job.title)", false)
                if job.autoOpenInWorkspace {
                    onImportDownloadedIPA?(verifiedURL)
                }
            } catch {
                job.status = .failed
                job.errorMessage = error.localizedDescription
                Haptics.error()
                onNotifyToast?(error.localizedDescription, true)
            }
        }
    }

    private func handleDownloadError(taskID: Int, error: Error, resumeData: Data?) {
        guard let jobID = taskMap.removeValue(forKey: taskID),
              let job = downloads.first(where: { $0.id == jobID }) else { return }
        activeTasks.removeValue(forKey: jobID)
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
            if job.status != .paused {
                job.status = .paused
            }
            if let resumeData { job.resumeData = resumeData }
            return
        }
        job.resumeData = resumeData
        job.status = .failed
        job.speedBytesPerSec = 0
        job.errorMessage = error.localizedDescription
        Haptics.error()
    }

    nonisolated private static func computeFullSHA256(url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = (try? handle.read(upToCount: 1_048_576)) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Minimalist UI: IPA Repo Hub, Source Manager & Direct Downloader
struct IPARepoHubView: View {
    let sourceStore: IPASourceStore
    let workspaceStore: IPAWorkspaceStore

    @State private var showAddSourceSheet = false
    @State private var showDirectURLSheet = false
    @State private var showManageSourcesSheet = false
    @State private var selectedAppForDetail: IPARepoApp?

    var body: some View {
        List {
            if !sourceStore.downloads.isEmpty {
                Section("Tiến trình tải xuống (\(sourceStore.downloads.count))") {
                    ForEach(sourceStore.downloads) { job in
                        DownloadJobRow(
                            job: job,
                            onPause: { sourceStore.pauseDownload(jobID: job.id) },
                            onResume: { sourceStore.resumeDownload(jobID: job.id) },
                            onCancel: { sourceStore.cancelDownload(jobID: job.id) },
                            onOpenInWorkspace: {
                                if let url = job.savedLocalURL {
                                    workspaceStore.importIPA(from: url)
                                }
                            }
                        )
                    }
                }
            }

            if sourceStore.sources.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("Chưa có Kho Nguồn IPA", systemImage: "globe")
                    } description: {
                        Text("Thêm URL nguồn JSON chuẩn AltStore / SideStore / ESign / Scarlet hoặc dán trực tiếp link .ipa để tải về máy.")
                    } actions: {
                        VStack(spacing: 8) {
                            Button {
                                Haptics.light()
                                showAddSourceSheet = true
                            } label: {
                                Label("Thêm nguồn JSON", systemImage: "plus")
                            }
                            .buttonStyle(StudioPrimaryButtonStyle(tint: .accentColor, height: 42, cornerRadius: 12))

                            Button {
                                Haptics.light()
                                showDirectURLSheet = true
                            } label: {
                                Label("Dán link .IPA trực tiếp", systemImage: "link")
                            }
                            .buttonStyle(StudioSecondaryButtonStyle(height: 38, cornerRadius: 11, fullWidth: true))
                        }
                        .frame(maxWidth: 240)
                    }
                    .listRowBackground(Color.clear)
                }
            } else {
                if sourceStore.sources.count > 1 {
                    Section {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                repoFilterPill(title: "Tất cả (\(sourceStore.apps.count))", isSelected: sourceStore.selectedSourceID == nil) {
                                    sourceStore.selectedSourceID = nil
                                    Haptics.selection()
                                }
                                ForEach(sourceStore.sources.filter(\.isEnabled)) { src in
                                    repoFilterPill(title: "\(src.name) (\(src.appCount))", isSelected: sourceStore.selectedSourceID == src.id) {
                                        sourceStore.selectedSourceID = src.id
                                        Haptics.selection()
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .frame(height: 34)
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                }

                if sourceStore.isRefreshing {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text(sourceStore.refreshProgressText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Ứng dụng (\(sourceStore.filteredApps.count))") {
                    if sourceStore.filteredApps.isEmpty {
                        Text("Không tìm thấy ứng dụng khớp từ khóa.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(sourceStore.filteredApps) { app in
                            Button {
                                Haptics.light()
                                selectedAppForDetail = app
                            } label: {
                                IPARepoAppRow(app: app) {
                                    sourceStore.startDownload(
                                        title: app.name,
                                        version: app.version,
                                        urlString: app.downloadURL,
                                        expectedSHA256: app.versions.first?.sha256,
                                        autoOpenInWorkspace: true
                                    )
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .navigationTitle("Kho Nguồn IPA")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: Bindable(sourceStore).searchQuery, prompt: "Tìm tên app, Bundle ID...")
        .refreshable {
            sourceStore.refreshAllSources()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        Haptics.light()
                        showAddSourceSheet = true
                    } label: {
                        Label("Thêm nguồn Repo (JSON / ESign)", systemImage: "plus.circle")
                    }

                    Button {
                        Haptics.light()
                        showDirectURLSheet = true
                    } label: {
                        Label("Tải từ link .IPA trực tiếp", systemImage: "arrow.down.circle")
                    }

                    if !sourceStore.sources.isEmpty {
                        Divider()
                        Button {
                            Haptics.light()
                            showManageSourcesSheet = true
                        } label: {
                            Label("Quản lý nguồn (\(sourceStore.sources.count))", systemImage: "list.bullet")
                        }

                        Button {
                            sourceStore.refreshAllSources()
                        } label: {
                            Label("Làm mới tất cả nguồn", systemImage: "arrow.clockwise")
                        }
                    }

                    if !sourceStore.downloads.isEmpty {
                        Divider()
                        Button("Dọn danh sách đã tải") {
                            sourceStore.clearFinishedDownloads()
                        }
                    }
                } label: {
                    Image(systemName: "plus.circle")
                }
            }
        }
        .sheet(isPresented: $showAddSourceSheet) {
            AddIPASourceSheet(sourceStore: sourceStore)
        }
        .sheet(isPresented: $showDirectURLSheet) {
            DirectIPADownloadSheet(sourceStore: sourceStore)
        }
        .sheet(isPresented: $showManageSourcesSheet) {
            ManageIPASourcesSheet(sourceStore: sourceStore)
        }
        .sheet(item: $selectedAppForDetail) { app in
            IPARepoAppDetailSheet(app: app, sourceStore: sourceStore)
        }
    }

    private func repoFilterPill(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    isSelected ? Color.accentColor : Color(uiColor: .secondarySystemGroupedBackground),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }
}

private struct IPARepoAppRow: View {
    let app: IPARepoApp
    let onDownload: () -> Void

    private let iconShape = RoundedRectangle(cornerRadius: 12, style: .continuous)

    var body: some View {
        HStack(spacing: 12) {
            if let iconStr = app.iconURL, let url = URL(string: iconStr) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        ZStack {
                            Color(uiColor: .tertiarySystemFill)
                            Image(systemName: "app.fill")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(width: 48, height: 48)
                .clipShape(iconShape)
            } else {
                ZStack {
                    Color(uiColor: .tertiarySystemFill)
                    Image(systemName: "app.fill")
                        .foregroundStyle(.secondary)
                }
                .frame(width: 48, height: 48)
                .clipShape(iconShape)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(app.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("v\(app.version) • \(app.formattedSize) • \(app.sourceName)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !app.subtitle.isEmpty {
                    Text(app.subtitle)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            Button("Tải", action: onDownload)
                .buttonStyle(StudioCompactPillButtonStyle(prominent: false, tint: .accentColor))
        }
        .padding(.vertical, 2)
    }
}

private struct DownloadJobRow: View {
    let job: IPADownloadJob
    let onPause: () -> Void
    let onResume: () -> Void
    let onCancel: () -> Void
    let onOpenInWorkspace: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(job.status.rawValue)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(statusColor)
                        if !job.formattedProgress.isEmpty && job.downloadedBytes > 0 {
                            Text("• \(job.formattedProgress)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        if !job.formattedSpeed.isEmpty {
                            Text("• \(job.formattedSpeed)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        if !job.formattedETA.isEmpty {
                            Text("(\(job.formattedETA))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                Spacer(minLength: 6)

                switch job.status {
                case .downloading:
                    Button(action: onPause) {
                        Image(systemName: "pause.fill")
                    }
                    .buttonStyle(StudioIconCircleButtonStyle(size: 28, tint: .primary))
                case .paused, .failed:
                    Button(action: onResume) {
                        Image(systemName: "play.fill")
                    }
                    .buttonStyle(StudioIconCircleButtonStyle(size: 28, tint: .accentColor))
                case .completed:
                    Button("Mở", action: onOpenInWorkspace)
                        .buttonStyle(StudioCompactPillButtonStyle(prominent: true, tint: .accentColor))
                default:
                    ProgressView().controlSize(.mini)
                }

                Button(role: .destructive, action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }

            if job.status == .downloading || job.status == .paused || job.status == .verifying {
                ProgressView(value: job.progress)
                    .progressViewStyle(.linear)
            }

            if let err = job.errorMessage {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(Color.red)
            }
        }
        .padding(.vertical, 2)
    }

    private var statusColor: Color {
        switch job.status {
        case .completed: return Color.green
        case .failed: return Color.red
        case .paused: return Color.orange
        default: return Color.blue
        }
    }
}

private struct IPARepoAppDetailSheet: View {
    let app: IPARepoApp
    let sourceStore: IPASourceStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 14) {
                            if let iconStr = app.iconURL, let url = URL(string: iconStr) {
                                AsyncImage(url: url) { phase in
                                    if case .success(let image) = phase {
                                        image.resizable().scaledToFill()
                                    } else {
                                        Color(uiColor: .tertiarySystemFill)
                                    }
                                }
                                .frame(width: 60, height: 60)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text(app.name).font(.headline)
                                Text(app.bundleIdentifier)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                Text("\(app.developerName) • \(app.sourceName)")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }

                        Button {
                            sourceStore.startDownload(
                                title: app.name,
                                version: app.version,
                                urlString: app.downloadURL,
                                expectedSHA256: app.versions.first?.sha256,
                                autoOpenInWorkspace: true
                            )
                            dismiss()
                        } label: {
                            Label("Tải v\(app.version) & Mở", systemImage: "arrow.down.circle.fill")
                        }
                        .buttonStyle(StudioPrimaryButtonStyle(tint: Color.blue, height: 42, cornerRadius: 12))
                    }
                    .padding(.vertical, 4)
                }

                if !app.localizedDescription.isEmpty {
                    Section("Mô tả") {
                        Text(app.localizedDescription)
                            .font(.subheadline)
                            .textSelection(.enabled)
                    }
                }

                Section("Phiên bản khả dụng (\(app.allVersions.count))") {
                    ForEach(app.allVersions) { ver in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("v\(ver.version)")
                                    .font(.subheadline.weight(.semibold).monospaced())
                                Text("\(ver.formattedSize)\(ver.date.map { " • \($0)" } ?? "")")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                if let desc = ver.localizedDescription, !desc.isEmpty {
                                    Text(desc)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(2)
                                }
                            }
                            Spacer(minLength: 8)
                            Button("Tải") {
                                sourceStore.startDownload(
                                    title: app.name,
                                    version: ver.version,
                                    urlString: ver.downloadURL,
                                    expectedSHA256: ver.sha256,
                                    autoOpenInWorkspace: true
                                )
                                dismiss()
                            }
                            .buttonStyle(StudioCompactPillButtonStyle(prominent: false, tint: .accentColor))
                        }
                    }
                }
            }
            .navigationTitle(app.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Đóng") { dismiss() }
                }
            }
        }
    }
}

private struct AddIPASourceSheet: View {
    let sourceStore: IPASourceStore
    @Environment(\.dismiss) private var dismiss
    @State private var inputText = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(
                        "https://example.com/apps.json (hỗ trợ dán nhiều link hoặc source[...] của ESign)",
                        text: $inputText,
                        axis: .vertical
                    )
                    .font(.caption.monospaced())
                    .lineLimit(3...8)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                    Button {
                        if let clip = UIPasteboard.general.string {
                            inputText = clip
                            Haptics.light()
                        }
                    } label: {
                        Label("Dán từ Clipboard", systemImage: "doc.on.clipboard")
                    }
                } header: {
                    Text("Đường dẫn nguồn IPA")
                } footer: {
                    Text("Hỗ trợ định dạng JSON chuẩn AltStore, SideStore, Feather, Scarlet và chuỗi mã hóa source[...] của ESign.")
                }
            }
            .navigationTitle("Thêm nguồn Repo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Hủy") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Thêm") {
                        sourceStore.addSources(from: inputText)
                        dismiss()
                    }
                    .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

private struct DirectIPADownloadSheet: View {
    let sourceStore: IPASourceStore
    @Environment(\.dismiss) private var dismiss
    @State private var urlText = ""
    @State private var customTitle = ""
    @State private var autoOpen = true

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://.../app.ipa", text: $urlText)
                        .font(.caption.monospaced())
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    TextField("Tên gợi nhớ (tùy chọn)", text: $customTitle)
                        .font(.subheadline)

                    Toggle("Tự mở vào Workspace sau khi tải", isOn: $autoOpen)

                    Button {
                        if let clip = UIPasteboard.general.string {
                            urlText = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                            Haptics.light()
                        }
                    } label: {
                        Label("Dán link từ Clipboard", systemImage: "doc.on.clipboard")
                    }
                } header: {
                    Text("Tải file .IPA từ đường dẫn trực tiếp")
                } footer: {
                    Text("Hỗ trợ tạm dừng/tiếp tục, kiểm tra định dạng ZIP hợp lệ và tự nạp vào Workspace.")
                }
            }
            .navigationTitle("Tải IPA trực tiếp")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Hủy") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Tải về") {
                        sourceStore.startDownload(
                            title: customTitle.trimmingCharacters(in: .whitespacesAndNewlines),
                            version: "",
                            urlString: urlText,
                            autoOpenInWorkspace: autoOpen
                        )
                        dismiss()
                    }
                    .disabled(urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

private struct ManageIPASourcesSheet: View {
    let sourceStore: IPASourceStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(sourceStore.sources) { src in
                    HStack(spacing: 10) {
                        Toggle(isOn: Binding(
                            get: { src.isEnabled },
                            set: { _ in sourceStore.toggleSourceEnabled(src.id) }
                        )) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(src.name)
                                    .font(.subheadline.weight(.semibold))
                                Text(src.url)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if let err = src.lastError {
                                    Text("Lỗi: \(err)")
                                        .font(.caption2)
                                        .foregroundStyle(Color.red)
                                } else {
                                    Text("\(src.appCount) ứng dụng")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            sourceStore.removeSource(src)
                        } label: {
                            Label("Xóa", systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle("Nguồn IPA (\(sourceStore.sources.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Xong") { dismiss() }
                }
            }
        }
    }
}

// ============================================================================
// TUEEHUB IPA STUDIO v8.0 — MODULE B: PURE-SWIFT .DEB EXTRACTOR (AR/TAR/GZ/XZ),
// MACH-O DYLIB PATH REWRITER / REMOVER & TWEAK VAULT
// ============================================================================

// MARK: - Pure-Swift Compression Stream Helper (Gzip / Raw Deflate / LZMA-XZ)
enum StreamDecompressor {
    static func decompress(
        _ data: Data,
        algorithm: compression_algorithm,
        maxOutputBytes: Int = 96 * 1024 * 1024
    ) -> Data? {
        guard !data.isEmpty else { return Data() }
        let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPtr.deallocate() }

        let initStatus = compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, algorithm)
        guard initStatus != COMPRESSION_STATUS_ERROR else { return nil }
        defer { compression_stream_destroy(streamPtr) }

        let chunkSize = 65_536
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { dstBuffer.deallocate() }

        let finalizeFlag: Int32 = 1 // COMPRESSION_STREAM_FINALIZE
        var output = Data()

        let success: Bool = data.withUnsafeBytes { rawSrc in
            guard let srcBase = rawSrc.bindMemory(to: UInt8.self).baseAddress else { return false }
            streamPtr.pointee.src_ptr = srcBase
            streamPtr.pointee.src_size = data.count

            while true {
                streamPtr.pointee.dst_ptr = dstBuffer
                streamPtr.pointee.dst_size = chunkSize
                let status = compression_stream_process(streamPtr, finalizeFlag)
                let produced = chunkSize - streamPtr.pointee.dst_size
                if produced > 0 {
                    output.append(dstBuffer, count: produced)
                }
                if output.count > maxOutputBytes { return false }
                if status == COMPRESSION_STATUS_END { return true }
                if status == COMPRESSION_STATUS_ERROR { return false }
                if produced == 0 && streamPtr.pointee.src_size == 0 { return true }
            }
        }
        return success ? output : nil
    }

    /// Giải nén dữ liệu GZIP (RFC 1952: bỏ header 10+ byte và trailer 8 byte rồi giải raw DEFLATE)
    static func decompressGzip(_ data: Data, maxOutputBytes: Int = 96 * 1024 * 1024) -> Data? {
        guard data.count > 18 else { return nil }
        let base = data.startIndex
        guard data[base] == 0x1F, data[base + 1] == 0x8B, data[base + 2] == 0x08 else { return nil }
        let flags = data[base + 3]
        var offset = 10

        // FEXTRA
        if (flags & 0x04) != 0 {
            guard offset + 2 <= data.count else { return nil }
            let xlen = Int(data[base + offset]) | (Int(data[base + offset + 1]) << 8)
            offset += 2 + xlen
        }
        // FNAME
        if (flags & 0x08) != 0 {
            while offset < data.count && data[base + offset] != 0 { offset += 1 }
            offset += 1
        }
        // FCOMMENT
        if (flags & 0x10) != 0 {
            while offset < data.count && data[base + offset] != 0 { offset += 1 }
            offset += 1
        }
        // FHCRC
        if (flags & 0x02) != 0 {
            offset += 2
        }

        guard offset < data.count - 8 else { return nil }
        let deflateSlice = data[(base + offset)..<(base + data.count - 8)]
        return decompress(Data(deflateSlice), algorithm: COMPRESSION_ZLIB, maxOutputBytes: maxOutputBytes)
    }

    static func decompressXZOrLZMA(_ data: Data, maxOutputBytes: Int = 96 * 1024 * 1024) -> Data? {
        decompress(data, algorithm: COMPRESSION_LZMA, maxOutputBytes: maxOutputBytes)
    }
}

// MARK: - Pure-Swift Debian (.deb / ar + tar) Extractor
struct DebControlMetadata: Codable, Hashable, Sendable {
    let packageID: String
    let name: String
    let version: String
    let author: String
    let descriptionText: String
    let depends: String
    let architecture: String

    var requiresSubstrate: Bool {
        let lower = depends.lowercased()
        return lower.contains("mobilesubstrate")
            || lower.contains("substitute")
            || lower.contains("ellekit")
            || lower.contains("preferenceloader")
    }
}

struct DebExtractedPayload: Sendable {
    let metadata: DebControlMetadata
    let extractedRootURL: URL
    let dylibURLs: [URL]
    let frameworkURLs: [URL]
    let bundleURLs: [URL]
    let plistURLs: [URL]
    let totalExtractedFiles: Int
}

enum DebianPackageError: LocalizedError, Sendable {
    case invalidArHeader
    case missingDataArchive
    case unsupportedCompression(String)
    case corruptedTar(String)

    var errorDescription: String? {
        switch self {
        case .invalidArHeader:
            return "Tệp không phải gói Debian (.deb) hợp lệ (thiếu chữ ký !<arch>)."
        case .missingDataArchive:
            return "Không tìm thấy gói dữ liệu data.tar.* bên trong file .deb."
        case .unsupportedCompression(let name):
            return "Chưa hỗ trợ thuật toán nén của \(name) (hỗ trợ .gz, .xz, .lzma và .tar thuần)."
        case .corruptedTar(let reason):
            return "Cấu trúc TAR bên trong .deb bị lỗi: \(reason)"
        }
    }
}

enum DebianPackageExtractor {
    private struct ArMember {
        let name: String
        let data: Data
    }

    private struct TarEntry {
        let path: String
        let typeFlag: UInt8
        let mode: Int
        let data: Data
    }

    static func extractDeb(debURL: URL, to destinationDir: URL) throws -> DebExtractedPayload {
        let needsScope = debURL.startAccessingSecurityScopedResource()
        defer { if needsScope { debURL.stopAccessingSecurityScopedResource() } }

        let rawDeb = try Data(contentsOf: debURL)
        let members = try parseArArchive(rawDeb)

        let fm = FileManager.default
        if fm.fileExists(atPath: destinationDir.path) {
            try fm.removeItem(at: destinationDir)
        }
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        var metadata = DebControlMetadata(
            packageID: debURL.deletingPathExtension().lastPathComponent,
            name: debURL.deletingPathExtension().lastPathComponent,
            version: "1.0",
            author: "Unknown",
            descriptionText: "",
            depends: "",
            architecture: "iphoneos-arm64"
        )

        if let controlMember = members.first(where: { $0.name.hasPrefix("control.tar") }),
           let controlTar = try? unpackTarData(from: controlMember),
           let controlEntries = try? parseTar(controlTar),
           let controlFile = controlEntries.first(where: { $0.path.hasSuffix("/control") || $0.path == "control" || $0.path == "./control" }),
           let controlStr = String(data: controlFile.data, encoding: .utf8) {
            metadata = parseControlText(controlStr, fallbackName: debURL.deletingPathExtension().lastPathComponent)
        }

        guard let dataMember = members.first(where: { $0.name.hasPrefix("data.tar") }) else {
            throw DebianPackageError.missingDataArchive
        }

        let dataTar = try unpackTarData(from: dataMember)
        let tarEntries = try parseTar(dataTar)

        var extractedCount = 0
        for entry in tarEntries {
            let cleanPath = sanitizeTarPath(entry.path)
            guard !cleanPath.isEmpty else { continue }
            let outURL = destinationDir.appendingPathComponent(cleanPath)
            guard outURL.standardizedFileURL.path.hasPrefix(destinationDir.standardizedFileURL.path) else { continue }

            // Directory ('5')
            if entry.typeFlag == 0x35 || entry.path.hasSuffix("/") {
                try fm.createDirectory(at: outURL, withIntermediateDirectories: true)
                continue
            }
            // Regular file ('0' or 0)
            if entry.typeFlag == 0x30 || entry.typeFlag == 0x00 {
                try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try entry.data.write(to: outURL, options: .atomic)
                if (entry.mode & 0o111) != 0 {
                    try? fm.setAttributes([.posixPermissions: entry.mode & 0o777], ofItemAtPath: outURL.path)
                }
                extractedCount += 1
            }
        }

        // Quét tìm dylib, framework, bundle, plist
        var dylibs: [URL] = []
        var frameworks: [URL] = []
        var bundles: [URL] = []
        var plists: [URL] = []

        if let enumerator = fm.enumerator(at: destinationDir, includingPropertiesForKeys: [.isDirectoryKey]) {
            while let obj = enumerator.nextObject() as? URL {
                let ext = obj.pathExtension.lowercased()
                let isDir = (try? obj.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if ext == "framework" && isDir {
                    frameworks.append(obj)
                    enumerator.skipDescendants()
                } else if ext == "bundle" && isDir {
                    bundles.append(obj)
                    enumerator.skipDescendants()
                } else if ext == "dylib" && !isDir {
                    dylibs.append(obj)
                } else if ext == "plist" && !isDir {
                    plists.append(obj)
                }
            }
        }

        return DebExtractedPayload(
            metadata: metadata,
            extractedRootURL: destinationDir,
            dylibURLs: dylibs.sorted { $0.lastPathComponent < $1.lastPathComponent },
            frameworkURLs: frameworks.sorted { $0.lastPathComponent < $1.lastPathComponent },
            bundleURLs: bundles.sorted { $0.lastPathComponent < $1.lastPathComponent },
            plistURLs: plists.sorted { $0.lastPathComponent < $1.lastPathComponent },
            totalExtractedFiles: extractedCount
        )
    }

    private static func parseArArchive(_ data: Data) throws -> [ArMember] {
        let magic = Data("!<arch>\n".utf8)
        guard data.count >= 8, data.prefix(8) == magic else {
            throw DebianPackageError.invalidArHeader
        }

        var members: [ArMember] = []
        var offset = 8
        let base = data.startIndex

        while offset + 60 <= data.count {
            let nameRaw = String(data: data[(base + offset)..<(base + offset + 16)], encoding: .ascii) ?? ""
            let sizeRaw = String(data: data[(base + offset + 48)..<(base + offset + 58)], encoding: .ascii)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
            guard let memberSize = Int(sizeRaw), memberSize >= 0 else { break }

            var memberName = nameRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            if memberName.hasSuffix("/") { memberName.removeLast() }

            var payloadStart = offset + 60
            var payloadLength = memberSize

            // BSD extended filename (#1/<len>)
            if memberName.hasPrefix("#1/"), let extLen = Int(memberName.dropFirst(3)),
               payloadStart + extLen <= data.count, extLen <= payloadLength {
                let extBytes = data[(base + payloadStart)..<(base + payloadStart + extLen)]
                let trimmedBytes = extBytes.prefix(while: { $0 != 0 })
                if let decoded = String(data: trimmedBytes, encoding: .utf8), !decoded.isEmpty {
                    memberName = decoded
                }
                payloadStart += extLen
                payloadLength -= extLen
            }

            guard payloadStart + payloadLength <= data.count else { break }
            let memberData = Data(data[(base + payloadStart)..<(base + payloadStart + payloadLength)])
            members.append(ArMember(name: memberName, data: memberData))

            offset = offset + 60 + memberSize
            if offset % 2 != 0 { offset += 1 }
        }
        return members
    }

    private static func unpackTarData(from member: ArMember) throws -> Data {
        let lower = member.name.lowercased()
        if lower.hasSuffix(".tar") {
            return member.data
        }
        if lower.hasSuffix(".gz") || lower.hasSuffix(".tgz") {
            guard let out = StreamDecompressor.decompressGzip(member.data) else {
                throw DebianPackageError.corruptedTar("Giải nén GZIP thất bại cho \(member.name)")
            }
            return out
        }
        if lower.hasSuffix(".xz") || lower.hasSuffix(".lzma") {
            guard let out = StreamDecompressor.decompressXZOrLZMA(member.data) else {
                throw DebianPackageError.corruptedTar("Giải nén LZMA/XZ thất bại cho \(member.name)")
            }
            return out
        }
        if lower.hasSuffix(".zst") || lower.hasSuffix(".bz2") {
            throw DebianPackageError.unsupportedCompression(member.name)
        }
        // Auto-detect magic bytes
        if member.data.count >= 2 && member.data[member.data.startIndex] == 0x1F && member.data[member.data.startIndex + 1] == 0x8B {
            if let out = StreamDecompressor.decompressGzip(member.data) { return out }
        }
        if member.data.count >= 6 && member.data[member.data.startIndex] == 0xFD && member.data[member.data.startIndex + 1] == 0x37 {
            if let out = StreamDecompressor.decompressXZOrLZMA(member.data) { return out }
        }
        throw DebianPackageError.unsupportedCompression(member.name)
    }

    private static func parseTar(_ tarData: Data) throws -> [TarEntry] {
        var entries: [TarEntry] = []
        var offset = 0
        let base = tarData.startIndex
        var pendingLongName: String?
        var pendingPaxPath: String?

        while offset + 512 <= tarData.count {
            let header = tarData[(base + offset)..<(base + offset + 512)]
            if header.allSatisfy({ $0 == 0 }) { break }

            let nameField = readNullTerminatedUTF8(header, start: 0, length: 100)
            let modeStr = readNullTerminatedUTF8(header, start: 100, length: 8).trimmingCharacters(in: .whitespacesAndNewlines)
            let sizeStr = readNullTerminatedUTF8(header, start: 124, length: 12).trimmingCharacters(in: .whitespacesAndNewlines)
            let typeFlag = header[header.startIndex + 156]
            let prefixField = readNullTerminatedUTF8(header, start: 345, length: 155)

            let fileMode = Int(modeStr, radix: 8) ?? 0o644
            let fileSize = parseTarSize(header: header, sizeStr: sizeStr)

            let dataStart = offset + 512
            guard dataStart + fileSize <= tarData.count else { break }
            let payload = Data(tarData[(base + dataStart)..<(base + dataStart + fileSize)])

            let paddedSize = ((fileSize + 511) / 512) * 512
            offset = dataStart + paddedSize

            // GNU LongName ('L')
            if typeFlag == 0x4C {
                pendingLongName = String(data: payload.prefix(while: { $0 != 0 }), encoding: .utf8)
                continue
            }
            // PAX Extended Header ('x' or 'g')
            if typeFlag == 0x78 || typeFlag == 0x67 {
                if let paxStr = String(data: payload, encoding: .utf8) {
                    for line in paxStr.components(separatedBy: "\n") {
                        if let eqRange = line.range(of: " path=") {
                            pendingPaxPath = String(line[eqRange.upperBound...])
                        }
                    }
                }
                continue
            }

            let resolvedPath: String
            if let pax = pendingPaxPath {
                resolvedPath = pax
                pendingPaxPath = nil
            } else if let gnu = pendingLongName {
                resolvedPath = gnu
                pendingLongName = nil
            } else if !prefixField.isEmpty {
                resolvedPath = "\(prefixField)/\(nameField)"
            } else {
                resolvedPath = nameField
            }

            entries.append(TarEntry(path: resolvedPath, typeFlag: typeFlag, mode: fileMode, data: payload))
        }
        return entries
    }

    private static func readNullTerminatedUTF8(_ slice: Data, start: Int, length: Int) -> String {
        let s = slice.startIndex + start
        let e = min(s + length, slice.endIndex)
        guard s < e else { return "" }
        let bytes = slice[s..<e].prefix(while: { $0 != 0 })
        return String(data: bytes, encoding: .utf8) ?? ""
    }

    private static func parseTarSize(header: Data, sizeStr: String) -> Int {
        let firstByte = header[header.startIndex + 124]
        if (firstByte & 0x80) != 0 {
            var val: UInt64 = 0
            for i in 1..<12 {
                val = (val << 8) | UInt64(header[header.startIndex + 124 + i])
            }
            return Int(min(val, UInt64(Int.max)))
        }
        return Int(sizeStr, radix: 8) ?? 0
    }

    private static func sanitizeTarPath(_ raw: String) -> String {
        var clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.hasPrefix("./") { clean.removeFirst(2) }
        while clean.hasPrefix("/") { clean.removeFirst() }
        if clean.contains("..") { return "" }
        return clean
    }

    private static func parseControlText(_ text: String, fallbackName: String) -> DebControlMetadata {
        var fields: [String: String] = [:]
        var lastKey: String?
        for line in text.components(separatedBy: .newlines) {
            if line.hasPrefix(" ") || line.hasPrefix("\t"), let key = lastKey {
                fields[key] = (fields[key] ?? "") + "\n" + line.trimmingCharacters(in: .whitespaces)
            } else if let colon = line.firstIndex(of: ":") {
                let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let val = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                fields[key] = val
                lastKey = key
            }
        }
        return DebControlMetadata(
            packageID: fields["package"] ?? fallbackName,
            name: fields["name"] ?? fields["package"] ?? fallbackName,
            version: fields["version"] ?? "1.0",
            author: fields["author"] ?? fields["maintainer"] ?? "Unknown",
            descriptionText: fields["description"] ?? "",
            depends: fields["depends"] ?? "",
            architecture: fields["architecture"] ?? "iphoneos-arm64"
        )
    }
}

// MARK: - Mach-O Advanced Dylib Manager (Rewrite LC_LOAD_DYLIB & Remove/Disable Dylib Load Command)
enum MachODylibManager {
    private static func appendU32LE(_ d: inout Data, _ v: UInt32) {
        d.append(UInt8(v & 0xFF))
        d.append(UInt8((v >> 8) & 0xFF))
        d.append(UInt8((v >> 16) & 0xFF))
        d.append(UInt8((v >> 24) & 0xFF))
    }

    private static func sliceOffsets(in handle: FileHandle) throws -> [UInt64] {
        try handle.seek(toOffset: 0)
        guard let probe = try handle.read(upToCount: 4096), probe.count >= 32 else {
            throw ZIPArchiveError.ioFailed("Không đọc được header Mach-O")
        }
        let magicLE = MachOInspector.readU32LE(probe, 0)
        let magicBE = MachOInspector.readU32BE(probe, 0)
        var offsets: [UInt64] = []
        if magicBE == 0xCAFEBABE {
            let nfat = Int(MachOInspector.readU32BE(probe, 4))
            for i in 0..<min(nfat, 8) {
                let off = 8 + i * 20
                guard off + 20 <= probe.count else { break }
                offsets.append(UInt64(MachOInspector.readU32BE(probe, off + 8)))
            }
        } else if magicLE == 0xFEEDFACF {
            offsets.append(0)
        } else {
            throw ZIPArchiveError.ioFailed("Tệp không phải Mach-O 64-bit hợp lệ")
        }
        return offsets
    }

    /// Đổi đường dẫn của một lệnh LC_LOAD_DYLIB (ví dụ chuyển /Library/Frameworks/CydiaSubstrate... sang @rpath/CydiaSubstrate.framework/CydiaSubstrate)
    static func rewriteDylibPath(in binaryURL: URL, oldPath: String, newPath: String) throws -> Int {
        guard !oldPath.isEmpty, !newPath.isEmpty, oldPath != newPath else { return 0 }
        let handle = try FileHandle(forUpdating: binaryURL)
        defer { try? handle.close() }

        let offsets = try sliceOffsets(in: handle)
        var rewrittenCount = 0

        for sliceOffset in offsets {
            try handle.seek(toOffset: sliceOffset)
            guard let header = try handle.read(upToCount: 32), header.count == 32,
                  MachOInspector.readU32LE(header, 0) == 0xFEEDFACF else { continue }

            let ncmds = Int(MachOInspector.readU32LE(header, 16))
            let sizeofcmds = Int(MachOInspector.readU32LE(header, 20))
            guard let cmdData = try handle.read(upToCount: sizeofcmds), cmdData.count == sizeofcmds else { continue }

            var pos = 0
            var newCmdBuffer = Data()
            var changedInSlice = false
            var minSectionOffset = UInt32.max

            for _ in 0..<ncmds {
                guard pos + 8 <= cmdData.count else { break }
                let cmd = MachOInspector.readU32LE(cmdData, pos)
                let cmdsize = Int(MachOInspector.readU32LE(cmdData, pos + 4))
                guard cmdsize >= 8, pos + cmdsize <= cmdData.count else { break }

                if cmd == 0x19 && cmdsize >= 72 {
                    let nsects = Int(MachOInspector.readU32LE(cmdData, pos + 64))
                    for s in 0..<nsects {
                        let sectPos = pos + 72 + s * 80
                        guard sectPos + 52 <= pos + cmdsize else { break }
                        let fileOff = MachOInspector.readU32LE(cmdData, sectPos + 48)
                        if fileOff > 0 && fileOff < minSectionOffset { minSectionOffset = fileOff }
                    }
                }

                let isDylibCmd = (cmd == 0x0C || cmd == 0x80000018 || cmd == 0x8000001F || cmd == 0x20 || cmd == 0x0D)
                if isDylibCmd, pos + 24 <= cmdData.count {
                    let strOff = Int(MachOInspector.readU32LE(cmdData, pos + 8))
                    if strOff < cmdsize {
                        let s = cmdData.startIndex + pos + strOff
                        let e = cmdData.startIndex + pos + cmdsize
                        let stop = cmdData[s..<e].firstIndex(of: 0) ?? e
                        let currentPath = String(data: cmdData[s..<stop], encoding: .utf8) ?? ""

                        if currentPath == oldPath {
                            let newBytes = Data(newPath.utf8)
                            let rawSize = 24 + newBytes.count + 1
                            let alignedSize = ((rawSize + 7) / 8) * 8

                            var rebuilt = Data(capacity: alignedSize)
                            appendU32LE(&rebuilt, cmd)
                            appendU32LE(&rebuilt, UInt32(alignedSize))
                            appendU32LE(&rebuilt, 24)
                            rebuilt.append(cmdData[(cmdData.startIndex + pos + 12)..<(cmdData.startIndex + pos + 24)])
                            rebuilt.append(newBytes)
                            while rebuilt.count < alignedSize { rebuilt.append(0) }
                            newCmdBuffer.append(rebuilt)
                            changedInSlice = true
                            rewrittenCount += 1
                            pos += cmdsize
                            continue
                        }
                    }
                }

                newCmdBuffer.append(cmdData[(cmdData.startIndex + pos)..<(cmdData.startIndex + pos + cmdsize)])
                pos += cmdsize
            }

            if changedInSlice {
                let endOfNewCmds = 32 + newCmdBuffer.count
                guard minSectionOffset == UInt32.max || endOfNewCmds <= Int(minSectionOffset) else {
                    throw ZIPArchiveError.ioFailed("Đường dẫn mới quá dài, vượt giới hạn khoảng trống header Mach-O.")
                }
                if newCmdBuffer.count < sizeofcmds {
                    newCmdBuffer.append(Data(count: sizeofcmds - newCmdBuffer.count))
                }
                try handle.seek(toOffset: sliceOffset + 32)
                try handle.write(contentsOf: newCmdBuffer)

                var sizeBytes = Data(capacity: 4)
                appendU32LE(&sizeBytes, UInt32(newCmdBuffer.count))
                try handle.seek(toOffset: sliceOffset + 20)
                try handle.write(contentsOf: sizeBytes)
            }
        }
        return rewrittenCount
    }

    /// Gỡ hoàn toàn một lệnh LC_LOAD_DYLIB khỏi Mach-O header và cập nhật lại ncmds/sizeofcmds an toàn
    static func removeDylibLoadCommand(in binaryURL: URL, targetPath: String) throws -> Int {
        guard !targetPath.isEmpty else { return 0 }
        let handle = try FileHandle(forUpdating: binaryURL)
        defer { try? handle.close() }

        let offsets = try sliceOffsets(in: handle)
        var removedCount = 0

        for sliceOffset in offsets {
            try handle.seek(toOffset: sliceOffset)
            guard let header = try handle.read(upToCount: 32), header.count == 32,
                  MachOInspector.readU32LE(header, 0) == 0xFEEDFACF else { continue }

            let ncmds = Int(MachOInspector.readU32LE(header, 16))
            let sizeofcmds = Int(MachOInspector.readU32LE(header, 20))
            guard let cmdData = try handle.read(upToCount: sizeofcmds), cmdData.count == sizeofcmds else { continue }

            var pos = 0
            var keptBuffer = Data()
            var keptCmds = 0
            var removedInSlice = 0

            for _ in 0..<ncmds {
                guard pos + 8 <= cmdData.count else { break }
                let cmd = MachOInspector.readU32LE(cmdData, pos)
                let cmdsize = Int(MachOInspector.readU32LE(cmdData, pos + 4))
                guard cmdsize >= 8, pos + cmdsize <= cmdData.count else { break }

                let isDylibCmd = (cmd == 0x0C || cmd == 0x80000018 || cmd == 0x8000001F || cmd == 0x20)
                if isDylibCmd, pos + 12 <= cmdData.count {
                    let strOff = Int(MachOInspector.readU32LE(cmdData, pos + 8))
                    if strOff < cmdsize {
                        let s = cmdData.startIndex + pos + strOff
                        let e = cmdData.startIndex + pos + cmdsize
                        let stop = cmdData[s..<e].firstIndex(of: 0) ?? e
                        let currentPath = String(data: cmdData[s..<stop], encoding: .utf8) ?? ""
                        if currentPath == targetPath {
                            removedInSlice += 1
                            removedCount += 1
                            pos += cmdsize
                            continue
                        }
                    }
                }

                keptBuffer.append(cmdData[(cmdData.startIndex + pos)..<(cmdData.startIndex + pos + cmdsize)])
                keptCmds += 1
                pos += cmdsize
            }

            if removedInSlice > 0 {
                let newSizeOfCmds = keptBuffer.count
                let zeroPadCount = max(0, sizeofcmds - newSizeOfCmds)
                var writePayload = keptBuffer
                if zeroPadCount > 0 {
                    writePayload.append(Data(count: zeroPadCount))
                }
                try handle.seek(toOffset: sliceOffset + 32)
                try handle.write(contentsOf: writePayload)

                var headerCounts = Data(capacity: 8)
                appendU32LE(&headerCounts, UInt32(keptCmds))
                appendU32LE(&headerCounts, UInt32(newSizeOfCmds))
                try handle.seek(toOffset: sliceOffset + 16)
                try handle.write(contentsOf: headerCounts)
            }
        }
        return removedCount
    }

    /// Tự động sửa các đường dẫn CydiaSubstrate/libsubstrate phổ biến trong dylib vừa trích từ .deb sang @rpath
    static func autoFixSubstratePaths(in dylibURL: URL) -> Int {
        let candidates: [(old: String, new: String)] = [
            ("/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate", "@rpath/CydiaSubstrate.framework/CydiaSubstrate"),
            ("/usr/lib/libsubstrate.dylib", "@rpath/CydiaSubstrate.framework/CydiaSubstrate"),
            ("/var/jb/usr/lib/libsubstrate.dylib", "@rpath/CydiaSubstrate.framework/CydiaSubstrate"),
            ("/var/jb/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate", "@rpath/CydiaSubstrate.framework/CydiaSubstrate"),
            ("/usr/lib/libellekit.dylib", "@rpath/CydiaSubstrate.framework/CydiaSubstrate"),
            ("/var/jb/usr/lib/libellekit.dylib", "@rpath/CydiaSubstrate.framework/CydiaSubstrate")
        ]
        var total = 0
        for pair in candidates {
            if let fixed = try? rewriteDylibPath(in: dylibURL, oldPath: pair.old, newPath: pair.new) {
                total += fixed
            }
        }
        return total
    }
}

// MARK: - Tweak Vault Models & Store (.deb / .dylib / .framework Library)
enum TweakItemKind: String, Codable, Sendable {
    case deb = "DEB"
    case dylib = "DYLIB"
}

struct StoredTweakItem: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let displayName: String
    let originalFileName: String
    let storedFolderName: String
    let kind: TweakItemKind
    let version: String
    let author: String
    let descriptionText: String
    let requiresSubstrate: Bool
    let dylibRelativePaths: [String]
    let frameworkRelativePaths: [String]
    let bundleRelativePaths: [String]
    let totalSizeBytes: Int64
    let importedAt: Date

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: totalSizeBytes, countStyle: .file)
    }
}

@Observable
@MainActor
final class TweakVaultStore {
    var tweaks: [StoredTweakItem] = []
    var isImporting = false
    var autoRewriteSubstrate = true

    @ObservationIgnored var onNotifyToast: ((String, Bool) -> Void)?

    nonisolated static var vaultDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("TweakVault_v8", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated private static var indexFileURL: URL {
        vaultDirectory.appendingPathComponent("tweaks_index.json")
    }

    init() {
        reloadTweaks()
    }

    func reloadTweaks() {
        Task {
            let loaded = await Task.detached(priority: .utility) { () -> [StoredTweakItem] in
                guard let data = try? Data(contentsOf: Self.indexFileURL) else { return [] }
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let list = (try? decoder.decode([StoredTweakItem].self, from: data)) ?? []
                let fm = FileManager.default
                return list.filter { fm.fileExists(atPath: Self.vaultDirectory.appendingPathComponent($0.storedFolderName).path) }
            }.value
            tweaks = loaded.sorted { $0.importedAt > $1.importedAt }
        }
    }

    private func persistTweaks() {
        let copy = tweaks
        Task.detached(priority: .utility) {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(copy) {
                try? data.write(to: Self.indexFileURL, options: .atomic)
            }
        }
    }

    func importTweakFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        isImporting = true

        Task {
            var added = 0
            var lastError: String?

            for url in urls {
                let ext = url.pathExtension.lowercased()
                guard ext == "deb" || ext == "dylib" else {
                    lastError = "Chỉ hỗ trợ nhập tệp .deb hoặc .dylib vào Kho Tweak."
                    continue
                }

                do {
                    let item = try await Task.detached(priority: .userInitiated) { () -> StoredTweakItem in
                        let id = UUID()
                        let folderName = id.uuidString
                        let itemDir = Self.vaultDirectory.appendingPathComponent(folderName, isDirectory: true)
                        let fm = FileManager.default
                        try fm.createDirectory(at: itemDir, withIntermediateDirectories: true)

                        if ext == "dylib" {
                            let scope = url.startAccessingSecurityScopedResource()
                            defer { if scope { url.stopAccessingSecurityScopedResource() } }
                            let dest = itemDir.appendingPathComponent(url.lastPathComponent)
                            try fm.copyItem(at: url, to: dest)
                            let size = (try? fm.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? 0
                            let info = MachOInspector.inspect(binaryURL: dest)
                            let needsSub = info?.linkedDylibs.contains(where: {
                                $0.localizedCaseInsensitiveContains("substrate") || $0.localizedCaseInsensitiveContains("ellekit")
                            }) ?? false
                            return StoredTweakItem(
                                id: id,
                                displayName: url.deletingPathExtension().lastPathComponent,
                                originalFileName: url.lastPathComponent,
                                storedFolderName: folderName,
                                kind: .dylib,
                                version: "1.0",
                                author: "Local Dylib",
                                descriptionText: "Thư viện động .dylib sẵn sàng inject vào Mach-O.",
                                requiresSubstrate: needsSub,
                                dylibRelativePaths: [url.lastPathComponent],
                                frameworkRelativePaths: [],
                                bundleRelativePaths: [],
                                totalSizeBytes: size,
                                importedAt: Date()
                            )
                        } else {
                            let payload = try DebianPackageExtractor.extractDeb(debURL: url, to: itemDir)
                            let rootPath = itemDir.standardizedFileURL.path

                            func rel(_ u: URL) -> String {
                                var p = u.standardizedFileURL.path
                                if p.hasPrefix(rootPath) { p = String(p.dropFirst(rootPath.count)) }
                                if p.hasPrefix("/") { p.removeFirst() }
                                return p
                            }

                            let folderSize = LocalizationCleaner.folderSize(itemDir)
                            return StoredTweakItem(
                                id: id,
                                displayName: payload.metadata.name,
                                originalFileName: url.lastPathComponent,
                                storedFolderName: folderName,
                                kind: .deb,
                                version: payload.metadata.version,
                                author: payload.metadata.author,
                                descriptionText: payload.metadata.descriptionText,
                                requiresSubstrate: payload.metadata.requiresSubstrate,
                                dylibRelativePaths: payload.dylibURLs.map(rel),
                                frameworkRelativePaths: payload.frameworkURLs.map(rel),
                                bundleRelativePaths: payload.bundleURLs.map(rel),
                                totalSizeBytes: folderSize,
                                importedAt: Date()
                            )
                        }
                    }.value

                    tweaks.insert(item, at: 0)
                    added += 1
                } catch {
                    lastError = error.localizedDescription
                }
            }

            isImporting = false
            if added > 0 {
                persistTweaks()
                Haptics.success()
                onNotifyToast?("Đã thêm \(added) tweak vào Kho Tweak", false)
            } else if let lastError {
                Haptics.error()
                onNotifyToast?(lastError, true)
            }
        }
    }

    func deleteTweak(_ item: StoredTweakItem) {
        let dir = Self.vaultDirectory.appendingPathComponent(item.storedFolderName)
        try? FileManager.default.removeItem(at: dir)
        tweaks.removeAll { $0.id == item.id }
        persistTweaks()
        Haptics.light()
        onNotifyToast?("Đã xóa tweak \(item.displayName)", false)
    }

    /// Inject toàn bộ .dylib, .framework và .bundle của 1 hoặc nhiều Tweak vào IPA hiện tại
    func injectTweaks(
        _ selectedTweaks: [StoredTweakItem],
        weakLoad: Bool,
        into workspace: IPAWorkspaceStore
    ) {
        guard let sum = workspace.summary, !selectedTweaks.isEmpty else { return }
        let appBundle = sum.appBundleURL
        let execName = sum.executableName
        let execURL = appBundle.appendingPathComponent(execName)
        let sigURL = appBundle.appendingPathComponent("_CodeSignature")
        let fwDir = appBundle.appendingPathComponent("Frameworks", isDirectory: true)
        let backupDir = workspace.undoBackupDir
        let fixSub = autoRewriteSubstrate

        workspace.isBusy = true
        workspace.busyTitle = "Đang tiêm \(selectedTweaks.count) Tweak"
        workspace.busyProgress = 0.2
        workspace.busyDetail = "Chuẩn bị dữ liệu & bản sao lưu Undo..."

        Task {
            do {
                let (step, logs) = try await Task.detached(priority: .userInitiated) { () -> (UndoStep?, [String]) in
                    let fm = FileManager.default
                    try fm.createDirectory(at: fwDir, withIntermediateDirectories: true)

                    var backupTargets: [URL] = [execURL, sigURL]
                    for tw in selectedTweaks {
                        let baseDir = Self.vaultDirectory.appendingPathComponent(tw.storedFolderName)
                        for relDylib in tw.dylibRelativePaths {
                            let name = (relDylib as NSString).lastPathComponent
                            backupTargets.append(fwDir.appendingPathComponent(name))
                        }
                        for relFw in tw.frameworkRelativePaths {
                            let name = (relFw as NSString).lastPathComponent
                            backupTargets.append(fwDir.appendingPathComponent(name))
                        }
                        for relBundle in tw.bundleRelativePaths {
                            let name = (relBundle as NSString).lastPathComponent
                            backupTargets.append(appBundle.appendingPathComponent(name))
                        }
                        _ = baseDir
                    }

                    let undoLabel = selectedTweaks.count == 1
                        ? "Tiêm Tweak \(selectedTweaks[0].displayName)"
                        : "Tiêm \(selectedTweaks.count) Tweak"
                    let undoStep = IPAWorkspaceStore.createUndoStep(label: undoLabel, for: backupTargets, rootBackupDir: backupDir)

                    var outLogs: [String] = []
                    for (idx, tw) in selectedTweaks.enumerated() {
                        let baseDir = Self.vaultDirectory.appendingPathComponent(tw.storedFolderName)
                        let prog = 0.25 + 0.7 * (Double(idx + 1) / Double(max(selectedTweaks.count, 1)))
                        Task { @MainActor [weak workspace] in
                            workspace?.busyProgress = prog
                            workspace?.busyDetail = "Tiêm \(tw.displayName)..."
                        }

                        // 1. Copy .bundle tài nguyên vào gốc .app
                        for relBundle in tw.bundleRelativePaths {
                            let src = baseDir.appendingPathComponent(relBundle)
                            let dest = appBundle.appendingPathComponent(src.lastPathComponent)
                            if fm.fileExists(atPath: src.path) {
                                if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: dest) }
                                try fm.copyItem(at: src, to: dest)
                                outLogs.append("✓ Chép resource: \(src.lastPathComponent)")
                            }
                        }

                        // 2. Copy .framework vào Frameworks/
                        for relFw in tw.frameworkRelativePaths {
                            let src = baseDir.appendingPathComponent(relFw)
                            let dest = fwDir.appendingPathComponent(src.lastPathComponent)
                            if fm.fileExists(atPath: src.path) {
                                if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: dest) }
                                try fm.copyItem(at: src, to: dest)
                                outLogs.append("✓ Chép framework: \(src.lastPathComponent)")
                            }
                        }

                        // 3. Inject từng .dylib vào Mach-O
                        for relDylib in tw.dylibRelativePaths {
                            let src = baseDir.appendingPathComponent(relDylib)
                            guard fm.fileExists(atPath: src.path) else { continue }
                            let msg = try MachODylibInjector.inject(
                                dylibSourceURL: src,
                                into: appBundle,
                                executableName: execName,
                                weakLoad: weakLoad
                            )
                            let injectedDest = fwDir.appendingPathComponent(src.lastPathComponent)
                            if fixSub {
                                let fixedCount = MachODylibManager.autoFixSubstratePaths(in: injectedDest)
                                if fixedCount > 0 {
                                    outLogs.append("✓ Đã chuyển \(fixedCount) đường dẫn Substrate sang @rpath trong \(src.lastPathComponent)")
                                }
                            }
                            outLogs.append("✓ \(msg)")
                        }
                    }

                    return (undoStep, outLogs)
                }.value

                workspace.pushUndoStep(step)
                for l in logs.reversed() { workspace.changeLog.insert(l, at: 0) }
                workspace.isBusy = false
                workspace.refreshWorkspace()
                Haptics.success()
                workspace.showToast("Đã tiêm xong \(selectedTweaks.count) Tweak vào IPA")
            } catch {
                workspace.isBusy = false
                Haptics.error()
                workspace.alertMessage = "Lỗi tiêm Tweak: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Minimalist UI: Tweak Vault & Batch .DEB / .DYLIB Injector
struct TweakVaultView: View {
    let tweakVault: TweakVaultStore
    let workspace: IPAWorkspaceStore

    @State private var selectedIDs: Set<UUID> = []
    @State private var useWeakLoad = false

    private var selectedTweaks: [StoredTweakItem] {
        tweakVault.tweaks.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        List {
            if tweakVault.tweaks.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("Kho Tweak trống", systemImage: "syringe")
                    } description: {
                        Text("Nhập file .deb hoặc .dylib để lưu trữ và tiêm hàng loạt vào bất kỳ IPA nào (tự động giải nén .deb, chép .bundle/.framework và vá đường dẫn CydiaSubstrate).")
                    } actions: {
                        Button {
                            pickTweakFiles()
                        } label: {
                            Label("Nhập .DEB / .DYLIB", systemImage: "plus")
                        }
                        .buttonStyle(StudioPrimaryButtonStyle(tint: .accentColor, height: 42, cornerRadius: 12, fullWidth: false))
                    }
                    .listRowBackground(Color.clear)
                }
            } else {
                Section {
                    Toggle("Dùng LC_LOAD_WEAK_DYLIB (An toàn)", isOn: $useWeakLoad)
                    Toggle("Tự vá đường dẫn Substrate sang @rpath", isOn: Bindable(tweakVault).autoRewriteSubstrate)

                    if workspace.summary != nil && !selectedTweaks.isEmpty {
                        Button {
                            tweakVault.injectTweaks(selectedTweaks, weakLoad: useWeakLoad, into: workspace)
                            selectedIDs.removeAll()
                        } label: {
                            Label(
                                "Tiêm \(selectedTweaks.count) Tweak vào IPA",
                                systemImage: "bolt.fill"
                            )
                        }
                        .buttonStyle(StudioPrimaryButtonStyle(tint: Color.blue, height: 42, cornerRadius: 12))
                    }
                } header: {
                    Text("Tùy chọn tiêm Tweak")
                } footer: {
                    Text(workspace.summary == nil
                         ? "Mở một file .ipa trước để bật nút tiêm."
                         : "Chạm để chọn một hoặc nhiều tweak rồi bấm Tiêm vào IPA.")
                }

                Section("Kho Tweak đã lưu (\(tweakVault.tweaks.count))") {
                    ForEach(tweakVault.tweaks) { item in
                        let isSelected = selectedIDs.contains(item.id)
                        Button {
                            if isSelected { selectedIDs.remove(item.id) }
                            else { selectedIDs.insert(item.id) }
                            Haptics.selection()
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(isSelected ? Color.blue : Color.secondary)
                                    .padding(.top, 2)

                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(item.displayName)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(item.kind.rawValue)
                                            .font(.system(size: 9, weight: .bold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background((item.kind == .deb ? Color.purple : Color.blue).opacity(0.16), in: Capsule())
                                            .foregroundStyle(item.kind == .deb ? Color.purple : Color.blue)
                                        if item.requiresSubstrate {
                                            Text("Substrate")
                                                .font(.system(size: 9, weight: .bold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.orange.opacity(0.16), in: Capsule())
                                                .foregroundStyle(Color.orange)
                                        }
                                    }

                                    Text("v\(item.version) • \(item.formattedSize) • \(item.dylibRelativePaths.count) dylib, \(item.bundleRelativePaths.count) bundle")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)

                                    if !item.descriptionText.isEmpty {
                                        Text(item.descriptionText)
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 2)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                selectedIDs.remove(item.id)
                                tweakVault.deleteTweak(item)
                            } label: {
                                Label("Xóa", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Kho Tweak (.deb/.dylib)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    pickTweakFiles()
                } label: {
                    if tweakVault.isImporting {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "plus")
                    }
                }
                .disabled(tweakVault.isImporting)
            }
        }
    }

    private func pickTweakFiles() {
        Haptics.light()
        var types: [UTType] = [.data, .item]
        for ext in ["deb", "dylib"] {
            if let t = UTType(filenameExtension: ext) { types.insert(t, at: 0) }
        }
        NativeFilePicker.shared.pick(allowsMultiple: true, types: types) { urls in
            tweakVault.importTweakFiles(urls)
        }
    }
}

// ============================================================================
// TUEEHUB IPA STUDIO v8.0 — MODULE C: DEEP MACH-O ANALYZER, OBJC CLASS/METHOD
// DUMPER, BINARY INTELLIGENCE SCANNER & STREAMING HEX VIEWER / ARM64 PATCHER
// ============================================================================

// MARK: - Deep Mach-O Structures (Segments, Sections, UUID, CodeSignature SuperBlob)
struct MachOSectionEntry: Identifiable, Hashable, Sendable {
    var id: String { "\(segmentName).\(sectionName)_\(fileOffset)" }
    let segmentName: String
    let sectionName: String
    let vmAddress: UInt64
    let size: UInt64
    let fileOffset: UInt32
    let flags: UInt32

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(min(size, UInt64(Int64.max))), countStyle: .file)
    }

    var formattedAddress: String {
        String(format: "0x%llX", vmAddress)
    }
}

struct MachOSegmentEntry: Identifiable, Hashable, Sendable {
    var id: String { "\(name)_\(fileOffset)" }
    let name: String
    let vmAddress: UInt64
    let vmSize: UInt64
    let fileOffset: UInt64
    let fileSize: UInt64
    let maxProt: UInt32
    let initProt: UInt32
    let sections: [MachOSectionEntry]

    var protectionString: String {
        let r = (initProt & 0x1) != 0 ? "r" : "-"
        let w = (initProt & 0x2) != 0 ? "w" : "-"
        let x = (initProt & 0x4) != 0 ? "x" : "-"
        return "\(r)\(w)\(x)"
    }

    var formattedFileSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(min(fileSize, UInt64(Int64.max))), countStyle: .file)
    }
}

struct CodeSignatureBlobDetail: Identifiable, Hashable, Sendable {
    var id: String { "\(slot)_\(offset)" }
    let slot: UInt32
    let magic: UInt32
    let offset: UInt32
    let length: UInt32
    let slotName: String
}

struct CodeSignatureSummary: Sendable {
    let identifier: String?
    let teamID: String?
    let hashTypeName: String
    let cdHashHex: String?
    let flags: UInt32
    let isAdHoc: Bool
    let isHardenedRuntime: Bool
    let isLinkerSigned: Bool
    let blobs: [CodeSignatureBlobDetail]
}

struct MachODeepReport: Sendable {
    let binaryURL: URL
    let binaryName: String
    let fileSizeBytes: Int64
    let isFatBinary: Bool
    let architectures: [String]
    let primarySliceOffset: UInt64
    let uuid: String?
    let isPIE: Bool
    let hasMainEntryPoint: Bool
    let entryOffset: UInt64?
    let sourceVersion: String?
    let minOS: String?
    let sdkVersion: String?
    let cryptID: UInt32?
    let segments: [MachOSegmentEntry]
    let totalLoadCommands: Int
    let usedHeaderBytes: Int
    let freeHeaderPaddingBytes: Int
    let codeSignature: CodeSignatureSummary?
    let objcClassCountEstimate: Int
    let objcMethodCountEstimate: Int

    var totalSectionsCount: Int {
        segments.reduce(0) { $0 + $1.sections.count }
    }
}

// MARK: - Deep Mach-O Parser (Segments, Sections, UUID, Entry, Header Space, CodeSignature)
enum MachODeepAnalyzer {
    private static func readU16LE(_ d: Data, _ off: Int) -> UInt16 {
        let b = d.startIndex + off
        return UInt16(d[b]) | (UInt16(d[b + 1]) << 8)
    }

    private static func readU32LE(_ d: Data, _ off: Int) -> UInt32 {
        MachOInspector.readU32LE(d, off)
    }

    private static func readU32BE(_ d: Data, _ off: Int) -> UInt32 {
        MachOInspector.readU32BE(d, off)
    }

    private static func readU64LE(_ d: Data, _ off: Int) -> UInt64 {
        let lo = UInt64(readU32LE(d, off))
        let hi = UInt64(readU32LE(d, off + 4))
        return lo | (hi << 32)
    }

    private static func readFixedCString(_ d: Data, _ off: Int, maxLen: Int) -> String {
        let s = d.startIndex + off
        let e = min(s + maxLen, d.endIndex)
        guard s < e else { return "" }
        let bytes = d[s..<e].prefix(while: { $0 != 0 })
        return String(data: bytes, encoding: .utf8) ?? ""
    }

    private static func decodePackedVersion(_ raw: UInt32) -> String {
        let major = (raw >> 16) & 0xFFFF
        let minor = (raw >> 8) & 0xFF
        let patch = raw & 0xFF
        return patch > 0 ? "\(major).\(minor).\(patch)" : "\(major).\(minor)"
    }

    private static func decodeSourceVersion(_ raw: UInt64) -> String {
        let a = (raw >> 40) & 0xFFFFFF
        let b = (raw >> 30) & 0x3FF
        let c = (raw >> 20) & 0x3FF
        let d = (raw >> 10) & 0x3FF
        let e = raw & 0x3FF
        if e > 0 { return "\(a).\(b).\(c).\(d).\(e)" }
        if d > 0 { return "\(a).\(b).\(c).\(d)" }
        return "\(a).\(b).\(c)"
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

    static func analyze(binaryURL: URL) -> MachODeepReport? {
        guard let handle = try? FileHandle(forReadingFrom: binaryURL) else { return nil }
        defer { try? handle.close() }

        let fileSize = Int64((try? handle.seekToEnd()) ?? 0)
        try? handle.seek(toOffset: 0)
        guard let probe = try? handle.read(upToCount: 4096), probe.count >= 32 else { return nil }

        let magicLE = readU32LE(probe, 0)
        let magicBE = readU32BE(probe, 0)
        var isFat = false
        var sliceOffsets: [UInt64] = []
        var archs: [String] = []

        if magicBE == 0xCAFEBABE {
            isFat = true
            let nfat = Int(readU32BE(probe, 4))
            for i in 0..<min(nfat, 8) {
                let off = 8 + i * 20
                guard off + 20 <= probe.count else { break }
                let cpu = readU32BE(probe, off)
                let sub = readU32BE(probe, off + 4)
                let sOff = UInt64(readU32BE(probe, off + 8))
                archs.append(archName(cpuType: cpu, cpuSubType: sub))
                sliceOffsets.append(sOff)
            }
        } else if magicLE == 0xFEEDFACF {
            let cpu = readU32LE(probe, 4)
            let sub = readU32LE(probe, 8)
            archs.append(archName(cpuType: cpu, cpuSubType: sub))
            sliceOffsets.append(0)
        } else {
            return nil
        }

        let primarySlice = sliceOffsets.first ?? 0
        try? handle.seek(toOffset: primarySlice)
        guard let header = try? handle.read(upToCount: 32), header.count == 32,
              readU32LE(header, 0) == 0xFEEDFACF else { return nil }

        let ncmds = Int(readU32LE(header, 16))
        let sizeofcmds = Int(readU32LE(header, 20))
        let headerFlags = readU32LE(header, 24)
        let isPIE = (headerFlags & 0x00200000) != 0

        let readLen = min(sizeofcmds, 2_500_000)
        guard let cmdData = try? handle.read(upToCount: readLen) else { return nil }

        var segments: [MachOSegmentEntry] = []
        var uuidString: String?
        var minOS: String?
        var sdkVersion: String?
        var sourceVersion: String?
        var cryptID: UInt32?
        var entryOff: UInt64?
        var codeSigOff: UInt32?
        var codeSigSize: UInt32?
        var minFirstSectionOffset = UInt32.max
        var objcClassSecSize: UInt64 = 0
        var objcMethSecSize: UInt64 = 0

        var pos = 0
        for _ in 0..<ncmds {
            guard pos + 8 <= cmdData.count else { break }
            let cmd = readU32LE(cmdData, pos)
            let cmdsize = Int(readU32LE(cmdData, pos + 4))
            guard cmdsize >= 8, pos + cmdsize <= cmdData.count else { break }

            switch cmd {
            case 0x19: // LC_SEGMENT_64
                if cmdsize >= 72 {
                    let segName = readFixedCString(cmdData, pos + 8, maxLen: 16)
                    let vmAddr = readU64LE(cmdData, pos + 24)
                    let vmSize = readU64LE(cmdData, pos + 32)
                    let fOff = readU64LE(cmdData, pos + 40)
                    let fSize = readU64LE(cmdData, pos + 48)
                    let maxP = readU32LE(cmdData, pos + 56)
                    let initP = readU32LE(cmdData, pos + 60)
                    let nsects = Int(readU32LE(cmdData, pos + 64))

                    var secs: [MachOSectionEntry] = []
                    for s in 0..<min(nsects, 256) {
                        let sp = pos + 72 + s * 80
                        guard sp + 80 <= pos + cmdsize else { break }
                        let sName = readFixedCString(cmdData, sp, maxLen: 16)
                        let sSeg = readFixedCString(cmdData, sp + 16, maxLen: 16)
                        let sAddr = readU64LE(cmdData, sp + 32)
                        let sSize = readU64LE(cmdData, sp + 40)
                        let sOff = readU32LE(cmdData, sp + 48)
                        let sFlags = readU32LE(cmdData, sp + 64)
                        if sOff > 0 && sOff < minFirstSectionOffset {
                            minFirstSectionOffset = sOff
                        }
                        if sName == "__objc_classname" { objcClassSecSize = sSize }
                        if sName == "__objc_methname" { objcMethSecSize = sSize }
                        secs.append(MachOSectionEntry(
                            segmentName: sSeg,
                            sectionName: sName,
                            vmAddress: sAddr,
                            size: sSize,
                            fileOffset: sOff,
                            flags: sFlags
                        ))
                    }
                    segments.append(MachOSegmentEntry(
                        name: segName,
                        vmAddress: vmAddr,
                        vmSize: vmSize,
                        fileOffset: fOff,
                        fileSize: fSize,
                        maxProt: maxP,
                        initProt: initP,
                        sections: secs
                    ))
                }

            case 0x1B: // LC_UUID
                if cmdsize >= 24 {
                    let b = cmdData.startIndex + pos + 8
                    let bytes = Array(cmdData[b..<(b + 16)])
                    uuidString = String(
                        format: "%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
                        bytes[0], bytes[1], bytes[2], bytes[3],
                        bytes[4], bytes[5], bytes[6], bytes[7],
                        bytes[8], bytes[9], bytes[10], bytes[11],
                        bytes[12], bytes[13], bytes[14], bytes[15]
                    )
                }

            case 0x2A: // LC_SOURCE_VERSION
                if cmdsize >= 16 {
                    sourceVersion = decodeSourceVersion(readU64LE(cmdData, pos + 8))
                }

            case 0x32: // LC_BUILD_VERSION
                if cmdsize >= 20 {
                    minOS = decodePackedVersion(readU32LE(cmdData, pos + 12))
                    sdkVersion = decodePackedVersion(readU32LE(cmdData, pos + 16))
                }

            case 0x24, 0x25: // LC_VERSION_MIN_IPHONEOS / MACOSX
                if cmdsize >= 16 {
                    if minOS == nil { minOS = decodePackedVersion(readU32LE(cmdData, pos + 8)) }
                    if sdkVersion == nil { sdkVersion = decodePackedVersion(readU32LE(cmdData, pos + 12)) }
                }

            case 0x2C, 0x21: // LC_ENCRYPTION_INFO_64 / 32
                if cmdsize >= 20 {
                    cryptID = readU32LE(cmdData, pos + 16)
                }

            case 0x80000028: // LC_MAIN
                if cmdsize >= 16 {
                    entryOff = readU64LE(cmdData, pos + 8)
                }

            case 0x1D: // LC_CODE_SIGNATURE
                if cmdsize >= 16 {
                    codeSigOff = readU32LE(cmdData, pos + 8)
                    codeSigSize = readU32LE(cmdData, pos + 12)
                }

            default:
                break
            }

            pos += cmdsize
        }

        let usedHeader = 32 + sizeofcmds
        let freePadding: Int
        if minFirstSectionOffset != UInt32.max && Int(minFirstSectionOffset) >= usedHeader {
            freePadding = Int(minFirstSectionOffset) - usedHeader
        } else {
            freePadding = 0
        }

        var sigSummary: CodeSignatureSummary?
        if let off = codeSigOff, let sz = codeSigSize {
            sigSummary = parseCodeSignatureSuperBlob(handle: handle, sliceOffset: primarySlice, dataOff: off, dataSize: sz)
        }

        return MachODeepReport(
            binaryURL: binaryURL,
            binaryName: binaryURL.lastPathComponent,
            fileSizeBytes: fileSize,
            isFatBinary: isFat,
            architectures: archs,
            primarySliceOffset: primarySlice,
            uuid: uuidString,
            isPIE: isPIE,
            hasMainEntryPoint: entryOff != nil,
            entryOffset: entryOff,
            sourceVersion: sourceVersion,
            minOS: minOS,
            sdkVersion: sdkVersion,
            cryptID: cryptID,
            segments: segments,
            totalLoadCommands: ncmds,
            usedHeaderBytes: usedHeader,
            freeHeaderPaddingBytes: freePadding,
            codeSignature: sigSummary,
            objcClassCountEstimate: Int(objcClassSecSize / 24),
            objcMethodCountEstimate: Int(objcMethSecSize / 18)
        )
    }

    private static func parseCodeSignatureSuperBlob(
        handle: FileHandle,
        sliceOffset: UInt64,
        dataOff: UInt32,
        dataSize: UInt32
    ) -> CodeSignatureSummary? {
        guard dataSize >= 20, dataSize <= 4_000_000 else { return nil }
        try? handle.seek(toOffset: sliceOffset + UInt64(dataOff))
        guard let sigData = try? handle.read(upToCount: Int(dataSize)), sigData.count >= 20 else { return nil }
        guard readU32BE(sigData, 0) == 0xFADE0CC0 else { return nil }

        let blobCount = Int(readU32BE(sigData, 8))
        var blobs: [CodeSignatureBlobDetail] = []
        var identifier: String?
        var teamID: String?
        var hashTypeName = "Unknown"
        var cdHashHex: String?
        var cdFlags: UInt32 = 0

        for i in 0..<min(blobCount, 48) {
            let ep = 12 + i * 8
            guard ep + 8 <= sigData.count else { break }
            let slot = readU32BE(sigData, ep)
            let bOff = Int(readU32BE(sigData, ep + 4))
            guard bOff >= 0, bOff + 8 <= sigData.count else { continue }
            let magic = readU32BE(sigData, bOff)
            let length = readU32BE(sigData, bOff + 4)

            blobs.append(CodeSignatureBlobDetail(
                slot: slot,
                magic: magic,
                offset: UInt32(bOff),
                length: length,
                slotName: codeSigSlotName(slot: slot, magic: magic)
            ))

            // CodeDirectory (0xFADE0C02)
            if magic == 0xFADE0C02 && slot == 0 && bOff + 44 <= sigData.count {
                let cdLen = Int(length)
                let version = readU32BE(sigData, bOff + 8)
                cdFlags = readU32BE(sigData, bOff + 12)
                let identOffset = Int(readU32BE(sigData, bOff + 20))
                let hashType = sigData[sigData.startIndex + bOff + 37]
                hashTypeName = codeSigHashName(hashType)

                if identOffset > 0 && bOff + identOffset < sigData.count {
                    let s = sigData.startIndex + bOff + identOffset
                    let stop = sigData[s..<sigData.endIndex].firstIndex(of: 0) ?? sigData.endIndex
                    identifier = String(data: sigData[s..<stop], encoding: .utf8)
                }

                if version >= 0x20200 && bOff + 52 <= sigData.count {
                    let teamOffset = Int(readU32BE(sigData, bOff + 48))
                    if teamOffset > 0 && bOff + teamOffset < sigData.count {
                        let s = sigData.startIndex + bOff + teamOffset
                        let stop = sigData[s..<sigData.endIndex].firstIndex(of: 0) ?? sigData.endIndex
                        let t = String(data: sigData[s..<stop], encoding: .utf8)
                        if let t, !t.isEmpty { teamID = t }
                    }
                }

                if bOff + cdLen <= sigData.count && cdLen > 0 {
                    let cdSlice = sigData[(sigData.startIndex + bOff)..<(sigData.startIndex + bOff + cdLen)]
                    let digest = SHA256.hash(data: cdSlice)
                    cdHashHex = digest.prefix(20).map { String(format: "%02x", $0) }.joined()
                }
            }
        }

        return CodeSignatureSummary(
            identifier: identifier,
            teamID: teamID,
            hashTypeName: hashTypeName,
            cdHashHex: cdHashHex,
            flags: cdFlags,
            isAdHoc: (cdFlags & 0x0002) != 0,
            isHardenedRuntime: (cdFlags & 0x10000) != 0,
            isLinkerSigned: (cdFlags & 0x20000) != 0,
            blobs: blobs
        )
    }

    private static func codeSigSlotName(slot: UInt32, magic: UInt32) -> String {
        switch slot {
        case 0: return "CodeDirectory (Primary)"
        case 2: return "Requirements"
        case 5: return "Entitlements (XML)"
        case 7: return "Entitlements (DER)"
        case 0x1000: return "Alternate CodeDirectory (SHA-256)"
        case 0x10000: return "CMS Signature (PKCS#7)"
        default:
            if magic == 0xFADE7171 { return "Entitlements XML" }
            if magic == 0xFADE0B01 { return "CMS Signature" }
            return String(format: "Slot 0x%X", slot)
        }
    }

    private static func codeSigHashName(_ hashType: UInt8) -> String {
        switch hashType {
        case 1: return "SHA-1"
        case 2: return "SHA-256"
        case 3: return "SHA-256 (Truncated)"
        case 4: return "SHA-384"
        default: return "Type \(hashType)"
        }
    }
}

// MARK: - Objective-C Class & Method Name Extractor (__TEXT,__objc_classname / __objc_methname)
struct ObjCSymbolDump: Sendable {
    let classNames: [String]
    let methodNames: [String]
    let wasClassTruncated: Bool
    let wasMethodTruncated: Bool
}

enum ObjCSymbolDumper {
    static func dump(from report: MachODeepReport, maxClasses: Int = 2500, maxMethods: Int = 4000) -> ObjCSymbolDump {
        guard let handle = try? FileHandle(forReadingFrom: report.binaryURL) else {
            return ObjCSymbolDump(classNames: [], methodNames: [], wasClassTruncated: false, wasMethodTruncated: false)
        }
        defer { try? handle.close() }

        let allSections = report.segments.flatMap(\.sections)
        let classSec = allSections.first(where: { $0.sectionName == "__objc_classname" })
        let methSec = allSections.first(where: { $0.sectionName == "__objc_methname" })

        let (classes, classTrunc) = readNullTerminatedStrings(
            handle: handle,
            sliceOffset: report.primarySliceOffset,
            section: classSec,
            maxItems: maxClasses,
            maxReadBytes: 2_500_000
        )
        let (methods, methTrunc) = readNullTerminatedStrings(
            handle: handle,
            sliceOffset: report.primarySliceOffset,
            section: methSec,
            maxItems: maxMethods,
            maxReadBytes: 3_500_000
        )

        return ObjCSymbolDump(
            classNames: classes,
            methodNames: methods,
            wasClassTruncated: classTrunc,
            wasMethodTruncated: methTrunc
        )
    }

    private static func readNullTerminatedStrings(
        handle: FileHandle,
        sliceOffset: UInt64,
        section: MachOSectionEntry?,
        maxItems: Int,
        maxReadBytes: Int
    ) -> ([String], Bool) {
        guard let sec = section, sec.fileOffset > 0, sec.size > 0 else { return ([], false) }
        let readLen = Int(min(sec.size, UInt64(maxReadBytes)))
        try? handle.seek(toOffset: sliceOffset + UInt64(sec.fileOffset))
        guard let data = try? handle.read(upToCount: readLen), !data.isEmpty else { return ([], false) }

        var results: [String] = []
        results.reserveCapacity(min(maxItems, 512))
        var startIdx = data.startIndex
        let endIdx = data.endIndex
        var truncated = sec.size > UInt64(maxReadBytes)

        while startIdx < endIdx {
            guard let zeroIdx = data[startIdx..<endIdx].firstIndex(of: 0) else { break }
            let len = zeroIdx - startIdx
            if len >= 2 && len <= 200,
               let str = String(data: data[startIdx..<zeroIdx], encoding: .ascii) {
                results.append(str)
                if results.count >= maxItems {
                    truncated = true
                    break
                }
            }
            startIdx = zeroIdx + 1
        }
        return (results, truncated)
    }
}

// MARK: - Categorized Binary Intelligence Scanner (Endpoints, Secrets, Jailbreak, Tracking)
enum BinaryIntelCategory: String, CaseIterable, Identifiable, Sendable {
    case endpoints = "API & Endpoint"
    case jailbreak = "Chống Jailbreak"
    case tracking = "Quảng cáo & Theo dõi"
    case secrets = "Khóa / Token nghi ngờ"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .endpoints: return "network"
        case .jailbreak: return "exclamationmark.shield.fill"
        case .tracking: return "eye.trianglebadge.exclamationmark"
        case .secrets: return "key.fill"
        }
    }

    var tintColor: Color {
        switch self {
        case .endpoints: return Color.blue
        case .jailbreak: return Color.orange
        case .tracking: return Color.purple
        case .secrets: return Color.red
        }
    }
}

struct BinaryIntelFinding: Identifiable, Hashable, Sendable {
    var id: String { "\(category.rawValue)|\(value)" }
    let category: BinaryIntelCategory
    let value: String
    let hint: String
}

enum BinaryIntelScanner {
    private static let jailbreakIndicators: [(token: String, hint: String)] = [
        ("/Applications/Cydia.app", "Kiểm tra sự tồn tại của Cydia"),
        ("/Applications/Sileo.app", "Kiểm tra sự tồn tại của Sileo"),
        ("/Applications/Zebra.app", "Kiểm tra sự tồn tại của Zebra"),
        ("/Library/MobileSubstrate", "Kiểm tra MobileSubstrate"),
        ("/var/jb/", "Kiểm tra Jailbreak Rootless (/var/jb)"),
        ("/usr/sbin/sshd", "Kiểm tra dịch vụ SSH"),
        ("/bin/bash", "Kiểm tra shell /bin/bash"),
        ("cydia://", "Kiểm tra URL Scheme Cydia"),
        ("sileo://", "Kiểm tra URL Scheme Sileo"),
        ("FridaGadget", "Phát hiện công cụ Frida"),
        ("DYLD_INSERT_LIBRARIES", "Kiểm tra biến môi trường inject dylib"),
        ("SubstrateLoader", "Phát hiện SubstrateLoader"),
        ("libhooker", "Phát hiện libhooker"),
        ("ellekit", "Phát hiện ElleKit")
    ]

    private static let trackingIndicators: [(token: String, hint: String)] = [
        ("googleads", "Google AdMob / Google Ads"),
        ("doubleclick.net", "Google DoubleClick Tracking"),
        ("appsflyer", "AppsFlyer Attribution SDK"),
        ("adjust.com", "Adjust Tracking SDK"),
        ("amplitude.com", "Amplitude Analytics"),
        ("mixpanel.com", "Mixpanel Analytics"),
        ("facebook.com/tr", "Facebook Pixel / Graph Tracking"),
        ("graph.facebook.com", "Facebook SDK"),
        ("app-measurement.com", "Firebase / Google Analytics"),
        ("branch.io", "Branch DeepLink & Attribution"),
        ("applovin", "AppLovin Ads SDK"),
        ("unityads", "Unity Ads SDK"),
        ("vungle", "Vungle / Liftoff Ads SDK"),
        ("ironsrc", "ironSource Ads SDK"),
        ("sentry.io", "Sentry Telemetry / Crash")
    ]

    static func scan(binaryURL: URL, maxPerCategory: Int = 80) -> [BinaryIntelFinding] {
        guard let handle = try? FileHandle(forReadingFrom: binaryURL) else { return [] }
        defer { try? handle.close() }

        var counts: [BinaryIntelCategory: Int] = [:]
        var seen: Set<String> = []
        var findings: [BinaryIntelFinding] = []

        let chunkSize = 512 * 1024
        let maxBytes = 48 * 1024 * 1024
        var scanned = 0
        var buffer: [UInt8] = []
        buffer.reserveCapacity(260)

        func addFinding(_ category: BinaryIntelCategory, value: String, hint: String) {
            let current = counts[category] ?? 0
            guard current < maxPerCategory else { return }
            let key = "\(category.rawValue)|\(value)"
            guard !seen.contains(key) else { return }
            seen.insert(key)
            counts[category] = current + 1
            findings.append(BinaryIntelFinding(category: category, value: value, hint: hint))
        }

        func inspectString(_ s: String) {
            let lower = s.lowercased()

            // 1. Jailbreak indicators
            for ind in jailbreakIndicators where lower.contains(ind.token.lowercased()) {
                addFinding(.jailbreak, value: String(s.prefix(160)), hint: ind.hint)
                return
            }

            // 2. Tracking / Ad SDK
            for ind in trackingIndicators where lower.contains(ind.token) {
                addFinding(.tracking, value: String(s.prefix(160)), hint: ind.hint)
                return
            }

            // 3. Potential hardcoded secrets / keys
            if s.hasPrefix("AIza") && s.count >= 30 && s.count <= 48 {
                addFinding(.secrets, value: s, hint: "Google API Key")
                return
            }
            if s.hasPrefix("AKIA") && s.count == 20 {
                addFinding(.secrets, value: s, hint: "AWS Access Key ID")
                return
            }
            if (s.hasPrefix("sk_live_") || s.hasPrefix("pk_live_")) && s.count >= 24 {
                addFinding(.secrets, value: String(s.prefix(80)), hint: "Stripe Key")
                return
            }
            if s.hasPrefix("eyJ") && s.contains(".") && s.count >= 50 && s.count <= 220 {
                addFinding(.secrets, value: String(s.prefix(120)), hint: "Chuỗi JWT / Base64 JSON")
                return
            }

            // 4. API endpoints
            if let range = s.range(of: "https://") ?? s.range(of: "http://") {
                var candidate = String(s[range.lowerBound...])
                let stopChars = CharacterSet(charactersIn: " \"'<>\\)}\n\r\t")
                if let stop = candidate.rangeOfCharacter(from: stopChars) {
                    candidate = String(candidate[..<stop.lowerBound])
                }
                if candidate.count >= 12 && candidate.contains(".")
                    && !candidate.contains("apple.com/DTDs")
                    && !candidate.contains("w3.org/")
                    && !candidate.contains("ns.adobe.com") {
                    addFinding(.endpoints, value: candidate, hint: "Đường dẫn mạng nhúng trong Binary")
                }
            }
        }

        func flushBuffer() {
            if buffer.count >= 6 && buffer.count <= 260,
               let str = String(bytes: buffer, encoding: .ascii) {
                inspectString(str)
            }
            buffer.removeAll(keepingCapacity: true)
        }

        while scanned < maxBytes {
            guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
            scanned += chunk.count
            chunk.withUnsafeBytes { raw in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                for i in 0..<raw.count {
                    let b = ptr[i]
                    if b >= 32 && b <= 126 {
                        if buffer.count < 260 { buffer.append(b) }
                    } else if !buffer.isEmpty {
                        flushBuffer()
                    }
                }
            }
        }
        flushBuffer()
        return findings
    }
}

// MARK: - Streaming Paged Hex Engine & ARM64 Binary Patcher
struct ARM64PatchPreset: Identifiable, Sendable {
    let id: String
    let title: String
    let hexBytes: String
    let detail: String

    static let presets: [ARM64PatchPreset] = [
        ARM64PatchPreset(id: "nop", title: "NOP (Bỏ qua 1 lệnh)", hexBytes: "1F 20 03 D5", detail: "ARM64 NOP (4 byte)"),
        ARM64PatchPreset(id: "ret", title: "RET (Thoát hàm ngay)", hexBytes: "C0 03 5F D6", detail: "ARM64 RET (4 byte)"),
        ARM64PatchPreset(id: "ret_true", title: "Trả về TRUE (1)", hexBytes: "20 00 80 D2 C0 03 5F D6", detail: "MOV X0, #1 ; RET (8 byte)"),
        ARM64PatchPreset(id: "ret_false", title: "Trả về FALSE (0)", hexBytes: "00 00 80 D2 C0 03 5F D6", detail: "MOV X0, #0 ; RET (8 byte)"),
        ARM64PatchPreset(id: "ret_max", title: "Trả về 999999", hexBytes: "E0 47 88 D2 E0 01 A0 F2 C0 03 5F D6", detail: "MOVZ/MOVK X0 ; RET (12 byte)")
    ]
}

struct HexSearchMatch: Identifiable, Hashable, Sendable {
    var id: UInt64 { offset }
    let offset: UInt64
    let previewHex: String
}

enum StreamingHexEngine {
    static let pageSize: Int = 4096

    static func fileSize(url: URL) -> UInt64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let sz = attrs[.size] as? NSNumber else { return 0 }
        return sz.uint64Value
    }

    static func readPage(url: URL, offset: UInt64, length: Int = pageSize) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? handle.close() }
        try? handle.seek(toOffset: offset)
        return (try? handle.read(upToCount: length)) ?? Data()
    }

    static func parseHexString(_ raw: String) -> Data? {
        let cleaned = raw
            .replacingOccurrences(of: "0x", with: "")
            .replacingOccurrences(of: "0X", with: "")
            .filter { $0.isHexDigit }
        guard !cleaned.isEmpty, cleaned.count % 2 == 0 else { return nil }
        var bytes = Data(capacity: cleaned.count / 2)
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2)
            guard let b = UInt8(cleaned[idx..<next], radix: 16) else { return nil }
            bytes.append(b)
            idx = next
        }
        return bytes
    }

    static func searchHexPattern(url: URL, pattern: Data, maxMatches: Int = 40) -> [HexSearchMatch] {
        guard !pattern.isEmpty, let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }

        let totalSize = (try? handle.seekToEnd()) ?? 0
        guard totalSize >= UInt64(pattern.count) else { return [] }
        try? handle.seek(toOffset: 0)

        let chunkSize = 512 * 1024
        let overlap = max(0, pattern.count - 1)
        var carry = Data()
        var currentFileOffset: UInt64 = 0
        var matches: [HexSearchMatch] = []

        while currentFileOffset < totalSize && matches.count < maxMatches {
            guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
            var window = carry
            window.append(chunk)
            let windowBaseOffset = currentFileOffset - UInt64(carry.count)

            var searchStart = window.startIndex
            while searchStart < window.endIndex && matches.count < maxMatches {
                guard let found = window.range(of: pattern, in: searchStart..<window.endIndex) else { break }
                let relIdx = found.lowerBound - window.startIndex
                let absOffset = windowBaseOffset + UInt64(relIdx)
                let previewEnd = min(found.lowerBound + 12, window.endIndex)
                let previewHex = window[found.lowerBound..<previewEnd].map { String(format: "%02X", $0) }.joined(separator: " ")
                matches.append(HexSearchMatch(offset: absOffset, previewHex: previewHex))
                searchStart = found.lowerBound + 1
            }

            currentFileOffset += UInt64(chunk.count)
            if overlap > 0 && window.count >= overlap {
                carry = Data(window.suffix(overlap))
            } else {
                carry = Data()
            }
        }
        return matches
    }

    static func writePatch(url: URL, at offset: UInt64, bytes: Data) throws {
        guard !bytes.isEmpty else {
            throw ZIPArchiveError.ioFailed("Dữ liệu Hex cần vá đang trống.")
        }
        let fSize = fileSize(url: url)
        guard offset + UInt64(bytes.count) <= fSize else {
            throw ZIPArchiveError.ioFailed("Vị trí offset vượt quá kích thước tệp (\(fSize) byte).")
        }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: bytes)
    }

    static func formatHexRows(data: Data, baseOffset: UInt64, bytesPerRow: Int = 8) -> [String] {
        guard !data.isEmpty else { return [] }
        var rows: [String] = []
        let count = data.count
        var i = 0
        while i < count {
            let end = min(i + bytesPerRow, count)
            let slice = data[(data.startIndex + i)..<(data.startIndex + end)]
            let addr = String(format: "%08llX", baseOffset + UInt64(i))
            var hexPart = slice.map { String(format: "%02X", $0) }.joined(separator: " ")
            if slice.count < bytesPerRow {
                hexPart += String(repeating: "   ", count: bytesPerRow - slice.count)
            }
            let asciiPart = slice.map { b -> String in
                (b >= 32 && b <= 126) ? String(UnicodeScalar(b)) : "."
            }.joined()
            rows.append("\(addr)  \(hexPart)  |\(asciiPart)|")
            i += bytesPerRow
        }
        return rows
    }
}

// MARK: - Minimalist UI: Deep Mach-O Inspector View
struct MachODeepInspectorView: View {
    let store: IPAWorkspaceStore
    let binaryURL: URL

    @State private var report: MachODeepReport?
    @State private var isLoading = true

    var body: some View {
        List {
            if isLoading {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Đang phân tích cấu trúc Mach-O...")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if let rep = report {
                Section("Thông tin cốt lõi") {
                    LabeledContent("Tệp thực thi", value: rep.binaryName)
                    LabeledContent("Kiến trúc", value: rep.architectures.joined(separator: ", "))
                    LabeledContent("Định dạng", value: rep.isFatBinary ? "Fat Universal" : "Thin 64-bit")
                    LabeledContent("ASLR / PIE", value: rep.isPIE ? "Bật (An toàn)" : "Tắt")
                    if let uuid = rep.uuid {
                        LabeledContent("LC_UUID", value: uuid)
                            .font(.caption.monospaced())
                    }
                    if let src = rep.sourceVersion {
                        LabeledContent("Source Version", value: src)
                    }
                    if let entry = rep.entryOffset {
                        LabeledContent("LC_MAIN Offset", value: String(format: "0x%llX", entry))
                    }
                    LabeledContent("Load Commands", value: "\(rep.totalLoadCommands) lệnh")
                    LabeledContent("Khoảng trống Header", value: "\(rep.freeHeaderPaddingBytes) byte")
                }

                Section("Công cụ phân tích nâng cao") {
                    NavigationLink {
                        ObjCSymbolExplorerView(report: rep, store: store)
                    } label: {
                        LabeledContent("Lớp & Hàm ObjC", value: "~\(rep.objcClassCountEstimate) lớp")
                    }

                    NavigationLink {
                        BinaryIntelView(binaryURL: binaryURL, store: store)
                    } label: {
                        LabeledContent("Quét Chuỗi Thông minh", value: "JB • Ads • Keys")
                    }

                    NavigationLink {
                        StreamingHexEditorView(fileURL: binaryURL, title: rep.binaryName, store: store)
                    } label: {
                        LabeledContent("Trình xem & Vá Hex / ARM64", value: "Mở")
                    }
                }

                if let sig = rep.codeSignature {
                    Section("Chữ ký số Mach-O (LC_CODE_SIGNATURE)") {
                        if let id = sig.identifier {
                            LabeledContent("Identifier", value: id)
                        }
                        if let team = sig.teamID {
                            LabeledContent("Team ID", value: team)
                        }
                        LabeledContent("Thuật toán Hash", value: sig.hashTypeName)
                        if let cdh = sig.cdHashHex {
                            LabeledContent("CDHash", value: String(cdh.prefix(16)) + "…")
                        }
                        LabeledContent("Kiểu ký", value: sig.isAdHoc ? "Ad-Hoc" : (sig.isLinkerSigned ? "Linker-Signed" : "Certificate"))
                        LabeledContent("Hardened Runtime", value: sig.isHardenedRuntime ? "Có" : "Không")
                        ForEach(sig.blobs) { blob in
                            HStack {
                                Text(blob.slotName)
                                    .font(.caption)
                                Spacer()
                                Text(ByteCountFormatter.string(fromByteCount: Int64(blob.length), countStyle: .file))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section("Segments & Sections (\(rep.segments.count) seg • \(rep.totalSectionsCount) sec)") {
                    ForEach(rep.segments) { seg in
                        DisclosureGroup {
                            if seg.sections.isEmpty {
                                Text("Không có section con.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(seg.sections) { sec in
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack {
                                            Text(sec.sectionName)
                                                .font(.caption.weight(.semibold).monospaced())
                                            Spacer()
                                            Text(sec.formattedSize)
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                        Text("VM: \(sec.formattedAddress) • FileOff: 0x\(String(sec.fileOffset, radix: 16).uppercased())")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        } label: {
                            HStack {
                                Text(seg.name)
                                    .font(.subheadline.weight(.semibold).monospaced())
                                Text(seg.protectionString)
                                    .font(.caption2.monospaced())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                                Spacer()
                                Text(seg.formattedFileSize)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } else {
                ContentUnavailableView(
                    "Không phân tích được Mach-O",
                    systemImage: "cpu",
                    description: Text("Tệp thực thi không đúng chuẩn Mach-O 64-bit.")
                )
            }
        }
        .navigationTitle("Soi sâu Mach-O")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            let url = binaryURL
            let parsed = await Task.detached(priority: .userInitiated) {
                MachODeepAnalyzer.analyze(binaryURL: url)
            }.value
            report = parsed
            isLoading = false
        }
    }
}

// MARK: - Minimalist UI: ObjC Class & Method Explorer
struct ObjCSymbolExplorerView: View {
    let report: MachODeepReport
    let store: IPAWorkspaceStore

    @State private var dump: ObjCSymbolDump?
    @State private var selectedTab = 0
    @State private var searchText = ""
    @State private var isLoading = true

    private var filteredItems: [String] {
        guard let dump else { return [] }
        let source = selectedTab == 0 ? dump.classNames : dump.methodNames
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return Array(source.prefix(400)) }
        return Array(source.filter { $0.localizedCaseInsensitiveContains(q) }.prefix(400))
    }

    var body: some View {
        List {
            Section {
                Picker("Loại biểu tượng", selection: $selectedTab) {
                    Text("Classes (\(dump?.classNames.count ?? 0))").tag(0)
                    Text("Methods (\(dump?.methodNames.count ?? 0))").tag(1)
                }
                .pickerStyle(.segmented)
            }

            if isLoading {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Đang trích xuất biểu tượng Objective-C...")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if filteredItems.isEmpty {
                ContentUnavailableView(
                    "Không có kết quả",
                    systemImage: "magnifyingglass",
                    description: Text("Ứng dụng viết thuần Swift không lộ ObjC hoặc từ khóa không khớp.")
                )
            } else {
                Section("Hiển thị \(filteredItems.count) kết quả") {
                    ForEach(filteredItems, id: \.self) { name in
                        Text(name)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .contextMenu {
                                Button {
                                    UIPasteboard.general.string = name
                                    Haptics.light()
                                    store.showToast("Đã sao chép \(name)")
                                } label: {
                                    Label("Sao chép", systemImage: "doc.on.doc")
                                }
                            }
                    }
                }
            }
        }
        .navigationTitle("ObjC Symbols")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Tìm tên class / selector (vd: VIP, Premium, Jailbreak)...")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    let text = filteredItems.prefix(200).joined(separator: "\n")
                    guard !text.isEmpty else { return }
                    UIPasteboard.general.string = text
                    Haptics.light()
                    store.showToast("Đã copy \(min(filteredItems.count, 200)) symbol")
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .disabled(filteredItems.isEmpty)
            }
        }
        .task {
            let rep = report
            let result = await Task.detached(priority: .userInitiated) {
                ObjCSymbolDumper.dump(from: rep)
            }.value
            dump = result
            isLoading = false
        }
    }
}

// MARK: - Minimalist UI: Categorized Binary Intelligence View
struct BinaryIntelView: View {
    let binaryURL: URL
    let store: IPAWorkspaceStore

    @State private var findings: [BinaryIntelFinding] = []
    @State private var selectedCategory: BinaryIntelCategory? = nil
    @State private var searchText = ""
    @State private var isScanning = true

    private var displayed: [BinaryIntelFinding] {
        var list = findings
        if let cat = selectedCategory {
            list = list.filter { $0.category == cat }
        }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            list = list.filter {
                $0.value.localizedCaseInsensitiveContains(q) || $0.hint.localizedCaseInsensitiveContains(q)
            }
        }
        return list
    }

    var body: some View {
        List {
            Section {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        filterChip(title: "Tất cả (\(findings.count))", active: selectedCategory == nil, color: .accentColor) {
                            selectedCategory = nil
                        }
                        ForEach(BinaryIntelCategory.allCases) { cat in
                            let c = findings.filter { $0.category == cat }.count
                            filterChip(title: "\(cat.rawValue) (\(c))", active: selectedCategory == cat, color: cat.tintColor) {
                                selectedCategory = cat
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(height: 34)
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.clear)

            if isScanning {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Đang phân loại chuỗi trong Binary...")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if displayed.isEmpty {
                ContentUnavailableView(
                    "Không có phát hiện nào",
                    systemImage: "checkmark.shield",
                    description: Text("Không phát hiện chuỗi khớp bộ lọc hiện tại.")
                )
            } else {
                Section("Phát hiện (\(displayed.count))") {
                    ForEach(displayed) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Image(systemName: item.category.icon)
                                    .font(.caption)
                                    .foregroundStyle(item.category.tintColor)
                                Text(item.hint)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(item.category.tintColor)
                            }
                            Text(item.value)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 2)
                        .contextMenu {
                            Button {
                                UIPasteboard.general.string = item.value
                                Haptics.light()
                                store.showToast("Đã sao chép")
                            } label: {
                                Label("Sao chép chuỗi", systemImage: "doc.on.doc")
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Quét Binary Thông minh")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Lọc kết quả...")
        .task {
            let url = binaryURL
            let scanned = await Task.detached(priority: .userInitiated) {
                BinaryIntelScanner.scan(binaryURL: url)
            }.value
            findings = scanned
            isScanning = false
        }
    }

    private func filterChip(title: String, active: Bool, color: Color, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(active ? Color.white : Color.primary)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(active ? color : Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Minimalist UI: Streaming Paged Hex Viewer & ARM64 Binary Patcher
struct StreamingHexEditorView: View {
    let fileURL: URL
    let title: String
    let store: IPAWorkspaceStore

    @State private var totalSize: UInt64 = 0
    @State private var currentOffset: UInt64 = 0
    @State private var hexRows: [String] = []
    @State private var jumpOffsetText = ""
    @State private var searchHexText = ""
    @State private var searchResults: [HexSearchMatch] = []
    @State private var isSearching = false
    @State private var showPatchSheet = false

    private var totalPages: Int {
        max(1, Int((totalSize + UInt64(StreamingHexEngine.pageSize) - 1) / UInt64(StreamingHexEngine.pageSize)))
    }

    private var currentPageNumber: Int {
        Int(currentOffset / UInt64(StreamingHexEngine.pageSize)) + 1
    }

    var body: some View {
        List {
            Section {
                HStack {
                    Text("Kích thước: \(ByteCountFormatter.string(fromByteCount: Int64(min(totalSize, UInt64(Int64.max))), countStyle: .file))")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("Trang \(currentPageNumber)/\(totalPages)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                }

                HStack(spacing: 8) {
                    TextField("Nhảy tới Offset (vd: 0x4000)", text: $jumpOffsetText)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Đi tới") {
                        jumpToHexOffset()
                    }
                    .buttonStyle(StudioCompactPillButtonStyle(prominent: false, tint: .accentColor))
                }

                HStack(spacing: 8) {
                    TextField("Tìm chuỗi Hex (vd: C0 03 5F D6)", text: $searchHexText)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(isSearching ? "..." : "Tìm") {
                        runHexSearch()
                    }
                    .buttonStyle(StudioCompactPillButtonStyle(prominent: true, tint: .accentColor))
                    .disabled(isSearching || searchHexText.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                HStack(spacing: 12) {
                    Button {
                        if currentOffset >= UInt64(StreamingHexEngine.pageSize) {
                            currentOffset -= UInt64(StreamingHexEngine.pageSize)
                            loadCurrentPage()
                        }
                    } label: {
                        Label("Trước", systemImage: "chevron.left")
                    }
                    .buttonStyle(StudioCompactPillButtonStyle(prominent: false, tint: .primary))
                    .disabled(currentOffset == 0)

                    Spacer()

                    Button {
                        let next = currentOffset + UInt64(StreamingHexEngine.pageSize)
                        if next < totalSize {
                            currentOffset = next
                            loadCurrentPage()
                        }
                    } label: {
                        Label("Sau", systemImage: "chevron.right")
                    }
                    .buttonStyle(StudioCompactPillButtonStyle(prominent: false, tint: .primary))
                    .disabled(currentOffset + UInt64(StreamingHexEngine.pageSize) >= totalSize)
                }
            }

            if !searchResults.isEmpty {
                Section("Kết quả tìm Hex (\(searchResults.count))") {
                    ForEach(searchResults) { match in
                        Button {
                            currentOffset = match.offset
                            loadCurrentPage()
                            Haptics.selection()
                        } label: {
                            HStack {
                                Text(String(format: "0x%llX", match.offset))
                                    .font(.caption.weight(.bold).monospaced())
                                    .foregroundStyle(.tint)
                                Spacer()
                                Text(match.previewHex)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }

            Section(String(format: "Hex Dump tại 0x%llX (4KB)", currentOffset)) {
                ScrollView(.horizontal, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(hexRows.enumerated()), id: \.offset) { _, row in
                            Text(row)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .navigationTitle("Hex: \(title)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Haptics.light()
                    showPatchSheet = true
                } label: {
                    Label("Vá Hex", systemImage: "wrench.and.screwdriver")
                }
            }
        }
        .sheet(isPresented: $showPatchSheet) {
            HexPatchSheet(
                fileURL: fileURL,
                initialOffset: currentOffset,
                store: store,
                onPatched: { patchedOffset in
                    currentOffset = patchedOffset
                    loadCurrentPage()
                }
            )
        }
        .onAppear {
            totalSize = StreamingHexEngine.fileSize(url: fileURL)
            loadCurrentPage()
        }
    }

    private func loadCurrentPage() {
        let url = fileURL
        let off = currentOffset
        Task {
            let rows = await Task.detached(priority: .userInitiated) {
                let pageData = StreamingHexEngine.readPage(url: url, offset: off)
                return StreamingHexEngine.formatHexRows(data: pageData, baseOffset: off, bytesPerRow: 8)
            }.value
            hexRows = rows
        }
    }

    private func jumpToHexOffset() {
        let cleaned = jumpOffsetText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "0x", with: "")
            .replacingOccurrences(of: "0X", with: "")
        guard let parsed = UInt64(cleaned, radix: 16), parsed < totalSize else {
            store.showToast("Offset không hợp lệ hoặc vượt quá kích thước file", isError: true)
            return
        }
        currentOffset = parsed
        loadCurrentPage()
        Haptics.light()
    }

    private func runHexSearch() {
        guard let pattern = StreamingHexEngine.parseHexString(searchHexText) else {
            store.showToast("Chuỗi Hex không hợp lệ (số ký tự phải chẵn)", isError: true)
            return
        }
        isSearching = true
        let url = fileURL
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                StreamingHexEngine.searchHexPattern(url: url, pattern: pattern)
            }.value
            searchResults = found
            isSearching = false
            Haptics.light()
            if found.isEmpty {
                store.showToast("Không tìm thấy mẫu Hex này")
            }
        }
    }
}

private struct HexPatchSheet: View {
    let fileURL: URL
    let initialOffset: UInt64
    let store: IPAWorkspaceStore
    let onPatched: (UInt64) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var offsetInput = ""
    @State private var hexBytesInput = ""
    @State private var errorMsg: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Vị trí & Dữ liệu Hex ghi đè") {
                    TextField("Offset Hex (vd: 0x1A2B0)", text: $offsetInput)
                        .font(.subheadline.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    TextField("Các byte Hex (vd: 20 00 80 D2 C0 03 5F D6)", text: $hexBytesInput, axis: .vertical)
                        .font(.subheadline.monospaced())
                        .lineLimit(2...4)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    if let err = errorMsg {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(Color.red)
                    }
                }

                Section("Mẫu lệnh ARM64 nhanh") {
                    ForEach(ARM64PatchPreset.presets) { preset in
                        Button {
                            hexBytesInput = preset.hexBytes
                            Haptics.selection()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(preset.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text("\(preset.hexBytes) — \(preset.detail)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Vá Hex Binary")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Hủy") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Ghi vá") {
                        applyPatch()
                    }
                }
            }
            .onAppear {
                offsetInput = String(format: "0x%llX", initialOffset)
            }
        }
    }

    private func applyPatch() {
        let cleanedOff = offsetInput
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "0x", with: "")
            .replacingOccurrences(of: "0X", with: "")
        guard let off = UInt64(cleanedOff, radix: 16) else {
            errorMsg = "Offset Hex không hợp lệ."
            return
        }
        guard let patchData = StreamingHexEngine.parseHexString(hexBytesInput) else {
            errorMsg = "Chuỗi byte Hex không hợp lệ."
            return
        }

        let target = fileURL
        let backupDir = store.undoBackupDir
        let label = String(format: "Vá Hex %@ @ 0x%llX", fileURL.lastPathComponent, off)

        Task {
            do {
                let step = try await Task.detached(priority: .userInitiated) {
                    let s = IPAWorkspaceStore.createUndoStep(label: label, for: [target], rootBackupDir: backupDir)
                    try StreamingHexEngine.writePatch(url: target, at: off, bytes: patchData)
                    return s
                }.value
                store.pushUndoStep(step)
                store.changeLog.insert("✓ \(label) (\(patchData.count) byte)", at: 0)
                store.refreshWorkspace()
                Haptics.success()
                store.showToast("Đã vá \(patchData.count) byte thành công")
                onPatched(off)
                dismiss()
            } catch {
                errorMsg = error.localizedDescription
                Haptics.error()
            }
        }
    }
}

// ============================================================================
// TUEEHUB IPA STUDIO v8.0 — MODULE D: PRIVACY & SECURITY AUDIT ENGINE,
// VISUAL PLIST TREE EDITOR, CUSTOM ENTITLEMENTS EDITOR & X.509 CERT MATCHER
// ============================================================================

// MARK: - X.509 Certificate <-> MobileProvision Cross-Matcher
struct CertMatchReport: Sendable {
    let p12SHA1: String
    let p12SHA256: String
    let p12Subject: String
    let provisionCertCount: Int
    let isMatched: Bool
    let isExpired: Bool
    let teamID: String
    let appIdentifier: String
    let summaryText: String
}

enum CertificateCrossMatcher {
    static func sha1Hex(_ data: Data) -> String {
        Insecure.SHA1.hash(data: data).map { String(format: "%02X", $0) }.joined()
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02X", $0) }.joined()
    }

    static func extractLeafCertificateDER(p12Data: Data, password: String) throws -> (der: Data, subject: String) {
        let cleanPwd = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPwd.isEmpty else { throw CertificateError.emptyPassword }
        let options: [String: Any] = [kSecImportExportPassphrase as String: cleanPwd]
        var rawItems: CFArray?
        let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &rawItems)
        if status == errSecAuthFailed { throw CertificateError.invalidP12Password }
        guard status == errSecSuccess else { throw CertificateError.corruptedP12(status: status) }
        guard let items = rawItems as? [[String: Any]] else { throw CertificateError.missingIdentityInP12 }

        for item in items {
            if let rawIdentity = item[kSecImportItemIdentity as String],
               CFGetTypeID(rawIdentity as CFTypeRef) == SecIdentityGetTypeID() {
                let identity = rawIdentity as! SecIdentity
                var certRef: SecCertificate?
                if SecIdentityCopyCertificate(identity, &certRef) == errSecSuccess, let cert = certRef {
                    let der = SecCertificateCopyData(cert) as Data
                    let subj = (SecCertificateCopySubjectSummary(cert) as String?) ?? "iOS Certificate"
                    return (der, subj)
                }
            }
        }
        throw CertificateError.missingIdentityInP12
    }

    static func extractDeveloperCertificates(from provisionData: Data) -> [Data] {
        guard let start = provisionData.range(of: Data("<plist".utf8)),
              let end = provisionData.range(of: Data("</plist>".utf8), in: start.lowerBound..<provisionData.endIndex) else {
            return []
        }
        let xmlData = provisionData.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: xmlData, options: [], format: nil) as? [String: Any],
              let certs = plist["DeveloperCertificates"] as? [Data] else {
            return []
        }
        return certs
    }

    static func extractProvisionEntitlementsXML(from provisionData: Data) -> String? {
        guard let start = provisionData.range(of: Data("<plist".utf8)),
              let end = provisionData.range(of: Data("</plist>".utf8), in: start.lowerBound..<provisionData.endIndex) else {
            return nil
        }
        let xmlData = provisionData.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: xmlData, options: [], format: nil) as? [String: Any],
              let ent = plist["Entitlements"] as? [String: Any],
              let entData = try? PropertyListSerialization.data(fromPropertyList: ent, format: .xml, options: 0),
              let xml = String(data: entData, encoding: .utf8) else {
            return nil
        }
        return xml
    }

    static func verifyMatch(for profile: CertificateProfile) -> CertMatchReport? {
        let p12URL = CertificateValidator.storedP12URL(for: profile)
        let provURL = CertificateValidator.storedProvisionURL(for: profile)
        guard let pwd = KeychainStore.read(account: profile.keychainPasswordAccount),
              let p12Data = try? Data(contentsOf: p12URL),
              let provData = try? Data(contentsOf: provURL),
              let leaf = try? extractLeafCertificateDER(p12Data: p12Data, password: pwd) else {
            return nil
        }

        let devCerts = extractDeveloperCertificates(from: provData)
        let leafSHA1 = sha1Hex(leaf.der)
        let leafSHA256 = sha256Hex(leaf.der)
        let matched = devCerts.contains(where: { sha256Hex($0) == leafSHA256 || $0 == leaf.der })

        let summary: String
        if profile.isExpired {
            summary = "Hồ sơ .mobileprovision đã hết hạn."
        } else if matched {
            summary = "Khớp chính xác 100%: Chứng chỉ .p12 có mặt trong DeveloperCertificates của .mobileprovision."
        } else {
            summary = "Cảnh báo lệch cặp: Tệp .p12 KHÔNG nằm trong danh sách DeveloperCertificates của .mobileprovision. Ký sẽ thất bại hoặc crash khi mở."
        }

        return CertMatchReport(
            p12SHA1: leafSHA1,
            p12SHA256: leafSHA256,
            p12Subject: leaf.subject,
            provisionCertCount: devCerts.count,
            isMatched: matched,
            isExpired: profile.isExpired,
            teamID: profile.provision.teamIdentifier,
            appIdentifier: profile.provision.applicationIdentifier,
            summaryText: summary
        )
    }
}

// MARK: - IPA Privacy & Security Audit Engine
enum AuditSeverity: String, Sendable {
    case pass = "Đạt"
    case info = "Thông tin"
    case warning = "Cảnh báo"
    case critical = "Nghiêm trọng"

    var color: Color {
        switch self {
        case .pass: return Color.green
        case .info: return Color.blue
        case .warning: return Color.orange
        case .critical: return Color.red
        }
    }

    var icon: String {
        switch self {
        case .pass: return "checkmark.circle.fill"
        case .info: return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .critical: return "xmark.octagon.fill"
        }
    }
}

struct IPAAuditFinding: Identifiable, Hashable, Sendable {
    let id: String
    let category: String
    let title: String
    let detail: String
    let severity: AuditSeverity
}

struct IPAAuditReport: Sendable {
    let score: Int
    let permissions: [IPAAuditFinding]
    let security: [IPAAuditFinding]
    let sdks: [IPAAuditFinding]
    let backgroundModes: [String]
    let querySchemes: [String]

    var markdownSummary: String {
        var lines: [String] = ["# Báo cáo Kiểm toán IPA (Điểm sẵn sàng: \(score)/100)\n"]
        lines.append("## Bảo mật & Sideload")
        for item in security {
            lines.append("- [\(item.severity.rawValue)] **\(item.title)**: \(item.detail)")
        }
        lines.append("\n## Quyền riêng tư (\(permissions.count))")
        for item in permissions {
            lines.append("- **\(item.title)**: \(item.detail)")
        }
        if !sdks.isEmpty {
            lines.append("\n## SDK & Frameworks phát hiện (\(sdks.count))")
            for item in sdks {
                lines.append("- [\(item.severity.rawValue)] **\(item.title)**: \(item.detail)")
            }
        }
        if !backgroundModes.isEmpty {
            lines.append("\n## Chế độ chạy nền (UIBackgroundModes)")
            lines.append(backgroundModes.joined(separator: ", "))
        }
        return lines.joined(separator: "\n")
    }
}

enum IPASecurityAuditor {
    private static let permissionLabels: [String: String] = [
        "NSCameraUsageDescription": "Camera",
        "NSMicrophoneUsageDescription": "Micro",
        "NSPhotoLibraryUsageDescription": "Thư viện Ảnh",
        "NSPhotoLibraryAddUsageDescription": "Lưu Ảnh vào Thư viện",
        "NSLocationWhenInUseUsageDescription": "Vị trí khi dùng app",
        "NSLocationAlwaysAndWhenInUseUsageDescription": "Vị trí luôn bật",
        "NSLocationAlwaysUsageDescription": "Vị trí chạy nền",
        "NSContactsUsageDescription": "Danh bạ",
        "NSCalendarsUsageDescription": "Lịch",
        "NSRemindersUsageDescription": "Lời nhắc",
        "NSBluetoothAlwaysUsageDescription": "Bluetooth",
        "NSBluetoothPeripheralUsageDescription": "Bluetooth ngoại vi",
        "NSFaceIDUsageDescription": "Face ID",
        "NSLocalNetworkUsageDescription": "Mạng cục bộ (LAN)",
        "NSUserTrackingUsageDescription": "Theo dõi quảng cáo (ATT)",
        "NSSpeechRecognitionUsageDescription": "Nhận diện giọng nói",
        "NSMotionUsageDescription": "Cảm biến chuyển động",
        "NSHealthShareUsageDescription": "Đọc dữ liệu Sức khỏe",
        "NSHealthUpdateUsageDescription": "Ghi dữ liệu Sức khỏe",
        "NFCReaderUsageDescription": "Đọc thẻ NFC"
    ]

    private static let knownSDKSignatures: [(keyword: String, name: String, note: String, severity: AuditSeverity)] = [
        ("googlemobileads", "Google AdMob", "SDK hiển thị quảng cáo Google.", .warning),
        ("applovinsdk", "AppLovin Ads", "SDK quảng cáo AppLovin.", .warning),
        ("fbcorekit", "Facebook SDK", "SDK đăng nhập / theo dõi Facebook.", .warning),
        ("appsflyer", "AppsFlyer", "SDK đo lường & theo dõi người dùng.", .warning),
        ("firebase", "Firebase SDK", "Dịch vụ Google Firebase (Analytics / Crashlytics).", .info),
        ("sentry", "Sentry SDK", "Thu thập báo cáo lỗi crash.", .info),
        ("unityframework", "Unity Engine", "Game / ứng dụng xây dựng bằng Unity.", .info),
        ("flutter", "Flutter Engine", "Ứng dụng đa nền tảng Flutter (Dart).", .info),
        ("cydiasubstrate", "CydiaSubstrate", "Khung hỗ trợ tiêm Tweak iOS.", .info),
        ("ellekit", "ElleKit", "Khung hỗ trợ tiêm Tweak hiện đại.", .info),
        ("libhooker", "libhooker", "Khung hook hàm cho Tweak.", .info)
    ]

    static func audit(summary: IPAWorkspaceSummary) -> IPAAuditReport {
        let plist = PlistHelper.readDict(url: summary.infoPlistURL) ?? [:]
        var score = 100
        var security: [IPAAuditFinding] = []
        var permissions: [IPAAuditFinding] = []
        var sdks: [IPAAuditFinding] = []

        // 1. FairPlay Encryption
        if summary.machO?.isEncrypted == true {
            score -= 40
            security.append(IPAAuditFinding(
                id: "sec_fairplay",
                category: "Binary",
                title: "Binary vẫn bị mã hóa FairPlay (cryptid = \(summary.machO?.cryptID ?? 1))",
                detail: "Không thể chạy sau khi ký lại bằng chứng chỉ cá nhân; cần file IPA đã giải mã.",
                severity: .critical
            ))
        } else {
            security.append(IPAAuditFinding(
                id: "sec_fairplay_ok",
                category: "Binary",
                title: "Binary đã giải mã hoàn toàn",
                detail: "Sẵn sàng để vá, tiêm Tweak và ký lại bằng chứng chỉ .p12.",
                severity: .pass
            ))
        }

        // 2. App Transport Security (ATS)
        if let ats = plist["NSAppTransportSecurity"] as? [String: Any],
           (ats["NSAllowsArbitraryLoads"] as? Bool) == true {
            score -= 10
            security.append(IPAAuditFinding(
                id: "sec_ats",
                category: "Mạng",
                title: "Bật NSAllowsArbitraryLoads (Cho phép HTTP không mã hóa)",
                detail: "Ứng dụng có thể gửi dữ liệu qua HTTP thường thay vì HTTPS.",
                severity: .warning
            ))
        } else {
            security.append(IPAAuditFinding(
                id: "sec_ats_ok",
                category: "Mạng",
                title: "Chính sách ATS chuẩn HTTPS",
                detail: "Không mở lỏng toàn bộ kết nối HTTP.",
                severity: .pass
            ))
        }

        // 3. PlugIns & Watch extensions
        if summary.hasPlugIns {
            score -= 12
            security.append(IPAAuditFinding(
                id: "sec_plugins",
                category: "Sideload",
                title: "Chứa \(summary.pluginNames.count) App Extensions (PlugIns)",
                detail: "Tài khoản Free Apple ID có thể bị lỗi giới hạn App ID nếu giữ lại các extension phụ.",
                severity: .warning
            ))
        }

        if summary.hasSupportedDevicesLimit {
            score -= 8
            security.append(IPAAuditFinding(
                id: "sec_devices",
                category: "Tương thích",
                title: "Có giới hạn UISupportedDevices",
                detail: "Một số đời iPhone/iPad sẽ bị từ chối cài nếu không gỡ key này.",
                severity: .warning
            ))
        }

        // 4. Privacy Usage Descriptions
        for (key, friendlyName) in permissionLabels.sorted(by: { $0.value < $1.value }) {
            if let desc = plist[key] as? String, !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let sev: AuditSeverity = (key == "NSUserTrackingUsageDescription" || key == "NSLocationAlwaysUsageDescription") ? .warning : .info
                permissions.append(IPAAuditFinding(
                    id: "perm_\(key)",
                    category: "Quyền",
                    title: friendlyName,
                    detail: "\(key): \(desc)",
                    severity: sev
                ))
            }
        }

        // 5. SDK / Framework detection
        let combinedTargets = (summary.frameworkNames + (summary.machO?.linkedDylibs ?? []))
            .map { $0.lowercased() }
        var detectedSDKNames: Set<String> = []
        for sig in knownSDKSignatures {
            if combinedTargets.contains(where: { $0.contains(sig.keyword) }) && !detectedSDKNames.contains(sig.name) {
                detectedSDKNames.insert(sig.name)
                if sig.severity == .warning { score -= 5 }
                sdks.append(IPAAuditFinding(
                    id: "sdk_\(sig.keyword)",
                    category: "SDK",
                    title: sig.name,
                    detail: sig.note,
                    severity: sig.severity
                ))
            }
        }

        let bgModes = (plist["UIBackgroundModes"] as? [String]) ?? []
        let querySchemes = (plist["LSApplicationQueriesSchemes"] as? [String]) ?? []

        return IPAAuditReport(
            score: max(0, min(100, score)),
            permissions: permissions,
            security: security,
            sdks: sdks,
            backgroundModes: bgModes,
            querySchemes: querySchemes
        )
    }
}

// MARK: - Visual Plist Tree Value Model & Recursive Editor
enum PlistValueKind: String, CaseIterable, Identifiable, Sendable {
    case string = "String"
    case bool = "Boolean"
    case integer = "Integer"
    case double = "Real"
    case array = "Array"
    case dictionary = "Dictionary"

    var id: String { rawValue }
}

enum PlistNodeValue: Equatable, Sendable {
    case string(String)
    case bool(Bool)
    case integer(Int)
    case double(Double)
    case date(Date)
    case data(Data)
    case array([PlistNodeValue])
    case dictionary([String: PlistNodeValue])

    var typeBadge: String {
        switch self {
        case .string: return "STR"
        case .bool: return "BOOL"
        case .integer: return "INT"
        case .double: return "NUM"
        case .date: return "DATE"
        case .data: return "DATA"
        case .array(let arr): return "ARR[\(arr.count)]"
        case .dictionary(let d): return "DICT{\(d.count)}"
        }
    }

    var badgeColor: Color {
        switch self {
        case .string: return Color.green
        case .bool: return Color.orange
        case .integer, .double: return Color.blue
        case .date, .data: return Color.secondary
        case .array: return Color.purple
        case .dictionary: return Color.indigo
        }
    }

    var previewText: String {
        switch self {
        case .string(let s): return s
        case .bool(let b): return b ? "true" : "false"
        case .integer(let i): return "\(i)"
        case .double(let d): return "\(d)"
        case .date(let dt): return dt.formatted(date: .abbreviated, time: .shortened)
        case .data(let d): return "\(d.count) byte"
        case .array(let arr): return "\(arr.count) phần tử"
        case .dictionary(let dict): return "\(dict.count) khóa"
        }
    }

    static func fromFoundation(_ obj: Any) -> PlistNodeValue {
        if let b = obj as? Bool {
            // Phân biệt NSNumber bool vs int trong Foundation
            if let num = obj as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(b)
            }
        }
        if let num = obj as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            let d = num.doubleValue
            if floor(d) == d && d >= Double(Int.min) && d <= Double(Int.max) {
                return .integer(num.intValue)
            }
            return .double(d)
        }
        if let s = obj as? String { return .string(s) }
        if let dt = obj as? Date { return .date(dt) }
        if let data = obj as? Data { return .data(data) }
        if let arr = obj as? [Any] { return .array(arr.map { fromFoundation($0) }) }
        if let dict = obj as? [String: Any] {
            var out: [String: PlistNodeValue] = [:]
            for (k, v) in dict { out[k] = fromFoundation(v) }
            return .dictionary(out)
        }
        return .string("\(obj)")
    }

    func toFoundation() -> Any {
        switch self {
        case .string(let s): return s
        case .bool(let b): return b
        case .integer(let i): return i
        case .double(let d): return d
        case .date(let dt): return dt
        case .data(let d): return d
        case .array(let arr): return arr.map { $0.toFoundation() }
        case .dictionary(let dict):
            var out: [String: Any] = [:]
            for (k, v) in dict { out[k] = v.toFoundation() }
            return out
        }
    }
}

struct VisualPlistTreeEditorView: View {
    let plistURL: URL
    let store: IPAWorkspaceStore

    @State private var rootValue: PlistNodeValue = .dictionary([:])
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var hasChanges = false

    var body: some View {
        Group {
            if isLoading {
                ProgressView("Đang nạp cây Plist...")
            } else if let err = loadError {
                ContentUnavailableView(
                    "Không đọc được Plist",
                    systemImage: "exclamationmark.triangle",
                    description: Text(err)
                )
            } else {
                PlistNodeListEditor(
                    title: plistURL.lastPathComponent,
                    node: $rootValue,
                    onMutated: { hasChanges = true }
                )
            }
        }
        .navigationTitle("Cây Plist: \(plistURL.lastPathComponent)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Lưu") {
                    saveTree()
                }
                .disabled(!hasChanges)
            }
        }
        .task {
            let url = plistURL
            let result: Result<PlistNodeValue, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let data = try Data(contentsOf: url)
                    let obj = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
                    return .success(PlistNodeValue.fromFoundation(obj))
                } catch {
                    return .failure(error)
                }
            }.value

            switch result {
            case .success(let val):
                rootValue = val
                loadError = nil
            case .failure(let err):
                loadError = err.localizedDescription
            }
            isLoading = false
        }
    }

    private func saveTree() {
        let target = plistURL
        let foundationObj = rootValue.toFoundation()
        let backupDir = store.undoBackupDir
        let label = "Sửa cây Plist \(plistURL.lastPathComponent)"

        Task {
            do {
                let step = try await Task.detached(priority: .userInitiated) {
                    let s = IPAWorkspaceStore.createUndoStep(label: label, for: [target], rootBackupDir: backupDir)
                    let xmlData = try PropertyListSerialization.data(fromPropertyList: foundationObj, format: .xml, options: 0)
                    try xmlData.write(to: target, options: .atomic)
                    return s
                }.value
                store.pushUndoStep(step)
                hasChanges = false
                store.changeLog.insert("✓ \(label)", at: 0)
                store.refreshWorkspace()
                Haptics.success()
                store.showToast("Đã lưu \(plistURL.lastPathComponent)")
            } catch {
                Haptics.error()
                store.alertMessage = "Lỗi lưu Plist: \(error.localizedDescription)"
            }
        }
    }
}

private struct PlistNodeListEditor: View {
    let title: String
    @Binding var node: PlistNodeValue
    let onMutated: () -> Void

    @State private var searchText = ""
    @State private var showAddSheet = false
    @State private var editingKey: String?
    @State private var editingArrayIndex: Int?
    @State private var scalarText = ""

    var body: some View {
        List {
            switch node {
            case .dictionary(let dict):
                let keys = dict.keys
                    .filter { searchText.isEmpty || $0.localizedCaseInsensitiveContains(searchText) }
                    .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }

                if keys.isEmpty {
                    Text(searchText.isEmpty ? "Dictionary trống." : "Không tìm thấy key khớp.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(keys, id: \.self) { key in
                        if let val = dict[key] {
                            dictionaryRow(key: key, value: val)
                        }
                    }
                    .onDelete { offsets in
                        if case .dictionary(var mutable) = node {
                            for idx in offsets {
                                mutable.removeValue(forKey: keys[idx])
                            }
                            node = .dictionary(mutable)
                            onMutated()
                            Haptics.light()
                        }
                    }
                }

            case .array(let arr):
                if arr.isEmpty {
                    Text("Array trống.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(arr.enumerated()), id: \.offset) { idx, val in
                        arrayRow(index: idx, value: val)
                    }
                    .onDelete { offsets in
                        if case .array(var mutable) = node {
                            mutable.remove(atOffsets: offsets)
                            node = .array(mutable)
                            onMutated()
                            Haptics.light()
                        }
                    }
                }

            default:
                Text(node.previewText)
                    .font(.caption.monospaced())
            }
        }
        .searchable(text: $searchText, prompt: "Tìm key trong \(title)...")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Haptics.light()
                    showAddSheet = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(isPresented: $showAddSheet) {
            PlistAddEntrySheet(
                isDictionary: {
                    if case .dictionary = node { return true }
                    return false
                }(),
                onAdd: { newKey, newValue in
                    if case .dictionary(var dict) = node {
                        dict[newKey] = newValue
                        node = .dictionary(dict)
                        onMutated()
                    } else if case .array(var arr) = node {
                        arr.append(newValue)
                        node = .array(arr)
                        onMutated()
                    }
                    Haptics.light()
                }
            )
        }
        .alert("Sửa giá trị \(editingKey ?? "#\(editingArrayIndex ?? 0)")", isPresented: Binding(
            get: { editingKey != nil || editingArrayIndex != nil },
            set: { if !$0 { editingKey = nil; editingArrayIndex = nil } }
        )) {
            TextField("Giá trị mới", text: $scalarText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Cập nhật") {
                commitScalarEdit()
            }
            Button("Hủy", role: .cancel) {
                editingKey = nil
                editingArrayIndex = nil
            }
        }
    }

    @ViewBuilder
    private func dictionaryRow(key: String, value: PlistNodeValue) -> some View {
        switch value {
        case .dictionary, .array:
            NavigationLink {
                PlistNodeListEditor(
                    title: key,
                    node: Binding(
                        get: {
                            if case .dictionary(let d) = node, let v = d[key] { return v }
                            return value
                        },
                        set: { updated in
                            if case .dictionary(var d) = node {
                                d[key] = updated
                                node = .dictionary(d)
                                onMutated()
                            }
                        }
                    ),
                    onMutated: onMutated
                )
                .navigationTitle(key)
            } label: {
                rowContent(title: key, value: value)
            }

        case .bool(let b):
            Toggle(isOn: Binding(
                get: { b },
                set: { newVal in
                    if case .dictionary(var d) = node {
                        d[key] = .bool(newVal)
                        node = .dictionary(d)
                        onMutated()
                        Haptics.selection()
                    }
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(key).font(.caption.weight(.semibold).monospaced())
                    Text("BOOL").font(.system(size: 9, weight: .bold)).foregroundStyle(Color.orange)
                }
            }

        default:
            Button {
                editingKey = key
                editingArrayIndex = nil
                scalarText = value.previewText
            } label: {
                rowContent(title: key, value: value)
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func arrayRow(index: Int, value: PlistNodeValue) -> some View {
        switch value {
        case .dictionary, .array:
            NavigationLink {
                PlistNodeListEditor(
                    title: "Item \(index)",
                    node: Binding(
                        get: {
                            if case .array(let a) = node, index < a.count { return a[index] }
                            return value
                        },
                        set: { updated in
                            if case .array(var a) = node, index < a.count {
                                a[index] = updated
                                node = .array(a)
                                onMutated()
                            }
                        }
                    ),
                    onMutated: onMutated
                )
                .navigationTitle("Item \(index)")
            } label: {
                rowContent(title: "[\(index)]", value: value)
            }

        case .bool(let b):
            Toggle(isOn: Binding(
                get: { b },
                set: { newVal in
                    if case .array(var a) = node, index < a.count {
                        a[index] = .bool(newVal)
                        node = .array(a)
                        onMutated()
                        Haptics.selection()
                    }
                }
            )) {
                Text("[\(index)]").font(.caption.weight(.semibold).monospaced())
            }

        default:
            Button {
                editingArrayIndex = index
                editingKey = nil
                scalarText = value.previewText
            } label: {
                rowContent(title: "[\(index)]", value: value)
            }
            .buttonStyle(.plain)
        }
    }

    private func rowContent(title: String, value: PlistNodeValue) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold).monospaced())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(value.previewText)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 6)
            Text(value.typeBadge)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(value.badgeColor.opacity(0.16), in: Capsule())
                .foregroundStyle(value.badgeColor)
        }
        .padding(.vertical, 2)
    }

    private func commitScalarEdit() {
        if let key = editingKey, case .dictionary(var dict) = node, let existing = dict[key] {
            dict[key] = convertScalar(scalarText, preserving: existing)
            node = .dictionary(dict)
            onMutated()
            Haptics.light()
        } else if let idx = editingArrayIndex, case .array(var arr) = node, idx < arr.count {
            arr[idx] = convertScalar(scalarText, preserving: arr[idx])
            node = .array(arr)
            onMutated()
            Haptics.light()
        }
        editingKey = nil
        editingArrayIndex = nil
    }

    private func convertScalar(_ raw: String, preserving original: PlistNodeValue) -> PlistNodeValue {
        switch original {
        case .integer:
            if let i = Int(raw.trimmingCharacters(in: .whitespaces)) { return .integer(i) }
            return .string(raw)
        case .double:
            if let d = Double(raw.trimmingCharacters(in: .whitespaces)) { return .double(d) }
            return .string(raw)
        case .bool:
            return .bool(["true", "1", "yes"].contains(raw.trimmingCharacters(in: .whitespaces).lowercased()))
        default:
            return .string(raw)
        }
    }
}

private struct PlistAddEntrySheet: View {
    let isDictionary: Bool
    let onAdd: (String, PlistNodeValue) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var keyName = ""
    @State private var kind: PlistValueKind = .string
    @State private var valueText = ""
    @State private var boolValue = true

    var body: some View {
        NavigationStack {
            Form {
                if isDictionary {
                    Section("Tên khóa (Key)") {
                        TextField("vd: UIFileSharingEnabled", text: $keyName)
                            .font(.subheadline.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section("Kiểu dữ liệu & Giá trị") {
                    Picker("Kiểu", selection: $kind) {
                        ForEach(PlistValueKind.allCases) { k in
                            Text(k.rawValue).tag(k)
                        }
                    }

                    switch kind {
                    case .bool:
                        Toggle("Giá trị Boolean", isOn: $boolValue)
                    case .string, .integer, .double:
                        TextField("Nhập giá trị...", text: $valueText)
                            .font(.subheadline.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    case .array:
                        Text("Sẽ tạo mảng rỗng [] — bấm vào để thêm phần tử con.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    case .dictionary:
                        Text("Sẽ tạo Dictionary rỗng {} — bấm vào để thêm khóa con.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(isDictionary ? "Thêm Key Plist" : "Thêm phần tử Array")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Hủy") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Thêm") {
                        let built: PlistNodeValue
                        switch kind {
                        case .string: built = .string(valueText)
                        case .bool: built = .bool(boolValue)
                        case .integer: built = .integer(Int(valueText.trimmingCharacters(in: .whitespaces)) ?? 0)
                        case .double: built = .double(Double(valueText.trimmingCharacters(in: .whitespaces)) ?? 0)
                        case .array: built = .array([])
                        case .dictionary: built = .dictionary([:])
                        }
                        onAdd(keyName.trimmingCharacters(in: .whitespacesAndNewlines), built)
                        dismiss()
                    }
                    .disabled(isDictionary && keyName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

// MARK: - Minimalist UI: Privacy & Security Audit View
struct IPASecurityAuditView: View {
    let store: IPAWorkspaceStore
    @State private var report: IPAAuditReport?

    var body: some View {
        List {
            if let rep = report {
                Section {
                    HStack(spacing: 16) {
                        ZStack {
                            Circle()
                                .stroke(scoreColor(rep.score).opacity(0.2), lineWidth: 6)
                                .frame(width: 58, height: 58)
                            Circle()
                                .trim(from: 0, to: Double(rep.score) / 100.0)
                                .stroke(scoreColor(rep.score), style: StrokeStyle(lineWidth: 6, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .frame(width: 58, height: 58)
                            Text("\(rep.score)")
                                .font(.headline.bold().monospacedDigit())
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Điểm sẵn sàng Sideload & Bảo mật")
                                .font(.subheadline.weight(.semibold))
                            Text("\(rep.permissions.count) quyền • \(rep.sdks.count) SDK phát hiện • \(rep.backgroundModes.count) chế độ nền")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("Bảo mật & Sideload (\(rep.security.count))") {
                    ForEach(rep.security) { item in
                        auditRow(item)
                    }
                }

                Section("Quyền riêng tư Info.plist (\(rep.permissions.count))") {
                    if rep.permissions.isEmpty {
                        Text("Không khai báo quyền riêng tư nhạy cảm nào.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(rep.permissions) { item in
                            auditRow(item)
                        }
                    }
                }

                if !rep.sdks.isEmpty {
                    Section("SDK & Thư viện bên thứ 3 (\(rep.sdks.count))") {
                        ForEach(rep.sdks) { item in
                            auditRow(item)
                        }
                    }
                }

                if !rep.backgroundModes.isEmpty {
                    Section("Chế độ chạy nền (UIBackgroundModes)") {
                        Text(rep.backgroundModes.joined(separator: ", "))
                            .font(.caption.monospaced())
                    }
                }

                if !rep.querySchemes.isEmpty {
                    Section("URL Schemes truy vấn (\(rep.querySchemes.count))") {
                        Text(rep.querySchemes.joined(separator: ", "))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
            } else {
                ProgressView("Đang kiểm toán IPA...")
            }
        }
        .navigationTitle("Kiểm toán Bảo mật")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let rep = report {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        UIPasteboard.general.string = rep.markdownSummary
                        Haptics.light()
                        store.showToast("Đã sao chép báo cáo kiểm toán")
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                }
            }
        }
        .task {
            guard let sum = store.summary else { return }
            let computed = await Task.detached(priority: .userInitiated) {
                IPASecurityAuditor.audit(summary: sum)
            }.value
            report = computed
        }
    }

    private func scoreColor(_ score: Int) -> Color {
        if score >= 80 { return Color.green }
        if score >= 55 { return Color.orange }
        return Color.red
    }

    private func auditRow(_ item: IPAAuditFinding) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: item.severity.icon)
                .foregroundStyle(item.severity.color)
                .padding(.top, 2)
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

// MARK: - Custom Entitlements Editor & Certificate Cross-Match Sheet
struct CustomEntitlementsEditorView: View {
    let store: IPAWorkspaceStore
    let certs: CertificateStore

    @State private var xmlText = ""
    @State private var useCustom = false
    @State private var validationError: String?

    var body: some View {
        Form {
            Section {
                Toggle("Áp dụng Entitlements tùy chỉnh khi ký Zsign", isOn: $useCustom)
                    .onChange(of: useCustom) { _, newVal in
                        store.setUseCustomEntitlements(newVal)
                    }

                HStack(spacing: 8) {
                    Button("Lấy từ Binary") {
                        if let binXML = store.summary?.machO?.entitlementsXML {
                            xmlText = binXML
                            validationError = nil
                            Haptics.light()
                        } else {
                            store.showToast("Binary không có Entitlements nhúng", isError: true)
                        }
                    }
                    .buttonStyle(StudioCompactPillButtonStyle(prominent: false, tint: .accentColor))

                    Button("Lấy từ Profile") {
                        if let active = certs.activeCertificate,
                           let data = try? Data(contentsOf: CertificateValidator.storedProvisionURL(for: active)),
                           let provXML = CertificateCrossMatcher.extractProvisionEntitlementsXML(from: data) {
                            xmlText = provXML
                            validationError = nil
                            Haptics.light()
                        } else {
                            store.showToast("Chưa có hồ sơ .mobileprovision hợp lệ", isError: true)
                        }
                    }
                    .buttonStyle(StudioCompactPillButtonStyle(prominent: false, tint: .accentColor))
                }
            } header: {
                Text("Entitlements khi ký lại ứng dụng")
            } footer: {
                Text("Khi bật, file XML bên dưới sẽ được truyền trực tiếp vào tham số entitlementsPath của Zsign khi ký trên máy.")
            }

            if let err = validationError {
                Section {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.red)
                }
            }

            Section("Nội dung XML Entitlements") {
                TextEditor(text: $xmlText)
                    .font(.system(.caption, design: .monospaced))
                    .frame(minHeight: 280)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }
        }
        .navigationTitle("Entitlements Tùy chỉnh")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Lưu") {
                    saveEntitlements()
                }
            }
        }
        .onAppear {
            useCustom = store.useCustomEntitlementsOnSign
            xmlText = store.loadCustomEntitlementsXML()
        }
    }

    private func saveEntitlements() {
        let trimmed = xmlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            store.clearCustomEntitlementsXML()
            useCustom = false
            store.setUseCustomEntitlements(false)
            validationError = nil
            store.showToast("Đã xóa Entitlements tùy chỉnh")
            return
        }
        do {
            let data = Data(trimmed.utf8)
            _ = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            try store.saveCustomEntitlementsXML(trimmed)
            validationError = nil
            Haptics.success()
            store.showToast("Đã lưu Entitlements tùy chỉnh")
        } catch {
            validationError = "XML Plist không hợp lệ: \(error.localizedDescription)"
            Haptics.error()
        }
    }
}

struct CertCrossMatchDetailView: View {
    let profile: CertificateProfile
    @State private var report: CertMatchReport?
    @State private var isLoading = true

    var body: some View {
        List {
            if isLoading {
                ProgressView("Đang đối chiếu dấu vân tay X.509...")
            } else if let rep = report {
                Section("Kết quả đối chiếu .p12 ↔ .mobileprovision") {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: (rep.isMatched && !rep.isExpired) ? "checkmark.seal.fill" : "xmark.octagon.fill")
                            .font(.title2)
                            .foregroundStyle((rep.isMatched && !rep.isExpired) ? Color.green : Color.red)
                        VStack(alignment: .leading, spacing: 4) {
                            Text((rep.isMatched && !rep.isExpired) ? "Cặp chứng chỉ khớp hợp lệ" : "Phát hiện lỗi khớp chứng chỉ")
                                .font(.subheadline.weight(.semibold))
                            Text(rep.summaryText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("Thông số X.509") {
                    LabeledContent("Chủ thể (.p12)", value: rep.p12Subject)
                    LabeledContent("Team ID", value: rep.teamID)
                    LabeledContent("App ID", value: rep.appIdentifier)
                    LabeledContent("Số cert trong Profile", value: "\(rep.provisionCertCount)")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("SHA-1 Fingerprint").font(.caption2).foregroundStyle(.secondary)
                        Text(rep.p12SHA1).font(.caption2.monospaced()).textSelection(.enabled)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("SHA-256 Fingerprint").font(.caption2).foregroundStyle(.secondary)
                        Text(rep.p12SHA256).font(.caption2.monospaced()).textSelection(.enabled)
                    }
                }
            } else {
                ContentUnavailableView(
                    "Không đọc được chứng chỉ",
                    systemImage: "exclamationmark.triangle",
                    description: Text("Không tìm thấy tệp .p12/.mobileprovision hoặc mật khẩu trong Keychain.")
                )
            }
        }
        .navigationTitle("Đối chiếu X.509")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            let prof = profile
            let res = await Task.detached(priority: .userInitiated) {
                CertificateCrossMatcher.verifyMatch(for: prof)
            }.value
            report = res
            isLoading = false
        }
    }
}

// ============================================================================
// TUEEHUB IPA STUDIO v8.0 — MODULE E: MULTI-WORKSPACE PROJECT MANAGER,
// PLUGINS (.APPEX) MANAGER, STORAGE BREAKDOWN ANALYZER & RE-INSTALL VAULT
// ============================================================================

// MARK: - Multi-Workspace Project Slot Models & Store
struct SavedWorkspaceProject: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var displayName: String
    var bundleID: String
    var version: String
    var sourceFileName: String
    var folderName: String
    var originalIPASize: Int64
    var sha256Short: String
    var totalFilesCount: Int
    var diskSizeBytes: Int64
    var savedAt: Date

    var formattedDiskSize: String {
        ByteCountFormatter.string(fromByteCount: diskSizeBytes, countStyle: .file)
    }
}

@Observable
@MainActor
final class WorkspaceProjectsStore {
    var projects: [SavedWorkspaceProject] = []
    var isWorking = false

    @ObservationIgnored var onNotifyToast: ((String, Bool) -> Void)?

    nonisolated static var projectsRootDir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("IPAProjects_v8", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated private static var indexURL: URL {
        projectsRootDir.appendingPathComponent("projects_index.json")
    }

    init() {
        reloadProjects()
    }

    func reloadProjects() {
        Task {
            let loaded = await Task.detached(priority: .utility) { () -> [SavedWorkspaceProject] in
                guard let data = try? Data(contentsOf: Self.indexURL) else { return [] }
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let list = (try? decoder.decode([SavedWorkspaceProject].self, from: data)) ?? []
                let fm = FileManager.default
                return list.filter {
                    fm.fileExists(atPath: Self.projectsRootDir.appendingPathComponent($0.folderName).path)
                }
            }.value
            projects = loaded.sorted { $0.savedAt > $1.savedAt }
        }
    }

    private func persistProjects() {
        let copy = projects
        Task.detached(priority: .utility) {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(copy) {
                try? data.write(to: Self.indexURL, options: .atomic)
            }
        }
    }

    func saveCurrentWorkspace(_ workspace: IPAWorkspaceStore, customName: String? = nil) {
        guard let sum = workspace.summary else {
            onNotifyToast?("Chưa có IPA nào đang mở để lưu.", true)
            return
        }
        guard !isWorking else { return }
        isWorking = true

        let srcRoot = sum.workspaceRoot
        let title = (customName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? customName!.trimmingCharacters(in: .whitespacesAndNewlines)
            : sum.displayName

        Task {
            do {
                let saved = try await Task.detached(priority: .userInitiated) { () -> SavedWorkspaceProject in
                    let id = UUID()
                    let folderName = "proj_\(id.uuidString)"
                    let destDir = Self.projectsRootDir.appendingPathComponent(folderName, isDirectory: true)
                    let fm = FileManager.default
                    if fm.fileExists(atPath: destDir.path) { try? fm.removeItem(at: destDir) }
                    try fm.copyItem(at: srcRoot, to: destDir)
                    let diskBytes = LocalizationCleaner.folderSize(destDir)
                    return SavedWorkspaceProject(
                        id: id,
                        displayName: title,
                        bundleID: sum.bundleID,
                        version: sum.version,
                        sourceFileName: sum.sourceFileName,
                        folderName: folderName,
                        originalIPASize: sum.originalIPASize,
                        sha256Short: sum.sha256Short,
                        totalFilesCount: sum.totalFilesCount,
                        diskSizeBytes: diskBytes,
                        savedAt: Date()
                    )
                }.value

                projects.insert(saved, at: 0)
                persistProjects()
                isWorking = false
                Haptics.success()
                onNotifyToast?("Đã lưu dự án \"\(saved.displayName)\"", false)
            } catch {
                isWorking = false
                Haptics.error()
                onNotifyToast?("Không lưu được dự án: \(error.localizedDescription)", true)
            }
        }
    }

    func loadProject(_ project: SavedWorkspaceProject, into workspace: IPAWorkspaceStore) {
        guard !isWorking else { return }
        isWorking = true
        workspace.isBusy = true
        workspace.busyTitle = "Đang chuyển dự án"
        workspace.busyProgress = 0.45
        workspace.busyDetail = project.displayName

        let projDir = Self.projectsRootDir.appendingPathComponent(project.folderName)
        let activeRoot = workspace.workspaceDir
        let undoDir = workspace.undoBackupDir

        Task {
            do {
                let analyzed = try await Task.detached(priority: .userInitiated) { () -> IPAWorkspaceSummary in
                    let fm = FileManager.default
                    guard fm.fileExists(atPath: projDir.path) else {
                        throw ZIPArchiveError.ioFailed("Thư mục dự án không còn tồn tại.")
                    }
                    if fm.fileExists(atPath: activeRoot.path) { try fm.removeItem(at: activeRoot) }
                    try? fm.removeItem(at: undoDir)
                    try fm.copyItem(at: projDir, to: activeRoot)
                    return try IPAWorkspaceStore.analyzeWorkspace(
                        root: activeRoot,
                        sourceName: project.sourceFileName,
                        originalSize: project.originalIPASize,
                        shaShort: project.sha256Short
                    )
                }.value

                workspace.applyLoadedProjectSummary(analyzed, projectTitle: project.displayName)
                workspace.isBusy = false
                isWorking = false
                Haptics.success()
                onNotifyToast?("Đã mở dự án \"\(project.displayName)\"", false)
            } catch {
                workspace.isBusy = false
                isWorking = false
                Haptics.error()
                workspace.alertMessage = error.localizedDescription
            }
        }
    }

    func deleteProject(_ project: SavedWorkspaceProject) {
        let dir = Self.projectsRootDir.appendingPathComponent(project.folderName)
        try? FileManager.default.removeItem(at: dir)
        projects.removeAll { $0.id == project.id }
        persistProjects()
        Haptics.light()
        onNotifyToast?("Đã xóa dự án \(project.displayName)", false)
    }
}

// MARK: - App Extensions (PlugIns/*.appex) Inspector & Bundle ID Synchronizer
struct AppExtensionItem: Identifiable, Hashable, Sendable {
    var id: String { url.path }
    let url: URL
    let folderName: String
    let displayName: String
    let bundleID: String
    let extensionPoint: String
    let sizeBytes: Int64
    let isMatchingMainBundle: Bool

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }

    var shortExtensionType: String {
        extensionPoint
            .replacingOccurrences(of: "com.apple.", with: "")
            .replacingOccurrences(of: "-extension", with: "")
    }
}

enum AppExtensionInspector {
    static func scanPlugIns(in appBundleURL: URL, mainBundleID: String) -> [AppExtensionItem] {
        let fm = FileManager.default
        let plugInsDir = appBundleURL.appendingPathComponent("PlugIns")
        guard let items = try? fm.contentsOfDirectory(at: plugInsDir, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return []
        }

        var results: [AppExtensionItem] = []
        for url in items where url.pathExtension.lowercased() == "appex" {
            let plistURL = url.appendingPathComponent("Info.plist")
            let dict = PlistHelper.readDict(url: plistURL) ?? [:]
            let name = (dict["CFBundleDisplayName"] as? String)
                ?? (dict["CFBundleName"] as? String)
                ?? url.deletingPathExtension().lastPathComponent
            let bid = (dict["CFBundleIdentifier"] as? String) ?? "unknown"
            let nsExt = (dict["NSExtension"] as? [String: Any]) ?? [:]
            let extPoint = (nsExt["NSExtensionPointIdentifier"] as? String) ?? "unknown"
            let size = LocalizationCleaner.folderSize(url)
            let matches = bid.hasPrefix(mainBundleID + ".")

            results.append(AppExtensionItem(
                url: url,
                folderName: url.lastPathComponent,
                displayName: name,
                bundleID: bid,
                extensionPoint: extPoint,
                sizeBytes: size,
                isMatchingMainBundle: matches
            ))
        }
        return results.sorted { $0.sizeBytes > $1.sizeBytes }
    }

    /// Đồng bộ CFBundleIdentifier của toàn bộ PlugIns/*.appex khớp với Bundle ID mới của app chính
    static func syncExtensionBundleIDs(in appBundleURL: URL, newMainBundleID: String) throws -> [String] {
        let items = scanPlugIns(in: appBundleURL, mainBundleID: newMainBundleID)
        var logs: [String] = []
        for item in items {
            let infoURL = item.url.appendingPathComponent("Info.plist")
            guard var dict = PlistHelper.readDict(url: infoURL) else { continue }
            let suffix = item.bundleID.components(separatedBy: ".").last
                ?? item.url.deletingPathExtension().lastPathComponent
            let targetBID = "\(newMainBundleID).\(suffix)"
            if item.bundleID != targetBID {
                dict["CFBundleIdentifier"] = targetBID
                try PlistHelper.writeDict(dict, to: infoURL)
                logs.append("✓ Đồng bộ \(item.folderName) → \(targetBID)")
            }
        }
        return logs
    }
}

// MARK: - IPA Storage Breakdown Analyzer
struct StorageCategoryBucket: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let icon: String
    let colorName: String
    let bytes: Int64
    let fileCount: Int

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var tintColor: Color {
        switch colorName {
        case "blue": return .blue
        case "purple": return .purple
        case "orange": return .orange
        case "green": return .green
        case "pink": return .pink
        default: return .secondary
        }
    }
}

struct HeavyFileEntry: Identifiable, Hashable, Sendable {
    var id: String { url.path }
    let url: URL
    let relativePath: String
    let sizeBytes: Int64

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

struct IPAStorageReport: Sendable {
    let totalBytes: Int64
    let totalFiles: Int
    let buckets: [StorageCategoryBucket]
    let topHeavyFiles: [HeavyFileEntry]

    var formattedTotal: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }
}

enum IPAStorageAnalyzer {
    private static let imageExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic", "pdf", "svg", "car"]
    private static let mediaExts: Set<String> = ["mp4", "mov", "m4v", "mp3", "m4a", "wav", "ogg", "caf", "aac", "aiff"]
    private static let codeExts: Set<String> = ["dylib", "metallib", "momd", "nib", "storyboardc", "mlmodelc"]

    static func analyze(appBundleURL: URL, mainExecutableName: String) -> IPAStorageReport {
        let fm = FileManager.default
        let rootPath = appBundleURL.standardizedFileURL.path
        guard let enumerator = fm.enumerator(
            at: appBundleURL,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]
        ) else {
            return IPAStorageReport(totalBytes: 0, totalFiles: 0, buckets: [], topHeavyFiles: [])
        }

        var binaryBytes: Int64 = 0; var binaryCount = 0
        var imageBytes: Int64 = 0; var imageCount = 0
        var lprojBytes: Int64 = 0; var lprojCount = 0
        var pluginBytes: Int64 = 0; var pluginCount = 0
        var mediaBytes: Int64 = 0; var mediaCount = 0
        var otherBytes: Int64 = 0; var otherCount = 0
        var totalBytes: Int64 = 0
        var totalFiles = 0
        var allFiles: [HeavyFileEntry] = []

        for case let url as URL in enumerator {
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if vals?.isDirectory == true { continue }
            let sz = Int64(vals?.fileSize ?? 0)
            totalBytes += sz
            totalFiles += 1

            let stdPath = url.standardizedFileURL.path
            var rel = stdPath
            if stdPath.hasPrefix(rootPath) {
                rel = String(stdPath.dropFirst(rootPath.count))
                if rel.hasPrefix("/") { rel.removeFirst() }
            }

            if sz >= 64_000 {
                allFiles.append(HeavyFileEntry(url: url, relativePath: rel, sizeBytes: sz))
            }

            let lowerRel = rel.lowercased()
            let ext = url.pathExtension.lowercased()

            if lowerRel.hasPrefix("plugins/") || lowerRel.hasPrefix("watch/") {
                pluginBytes += sz; pluginCount += 1
            } else if lowerRel.contains(".lproj/") {
                lprojBytes += sz; lprojCount += 1
            } else if lowerRel.hasPrefix("frameworks/") || url.lastPathComponent == mainExecutableName || codeExts.contains(ext) {
                binaryBytes += sz; binaryCount += 1
            } else if imageExts.contains(ext) {
                imageBytes += sz; imageCount += 1
            } else if mediaExts.contains(ext) {
                mediaBytes += sz; mediaCount += 1
            } else {
                otherBytes += sz; otherCount += 1
            }
        }

        let rawBuckets: [StorageCategoryBucket] = [
            StorageCategoryBucket(id: "bin", title: "Binary & Frameworks", icon: "cpu", colorName: "blue", bytes: binaryBytes, fileCount: binaryCount),
            StorageCategoryBucket(id: "img", title: "Hình ảnh & Assets.car", icon: "photo", colorName: "orange", bytes: imageBytes, fileCount: imageCount),
            StorageCategoryBucket(id: "media", title: "Âm thanh & Video", icon: "waveform", colorName: "pink", bytes: mediaBytes, fileCount: mediaCount),
            StorageCategoryBucket(id: "plugin", title: "PlugIns & Watch", icon: "puzzlepiece.extension", colorName: "purple", bytes: pluginBytes, fileCount: pluginCount),
            StorageCategoryBucket(id: "lproj", title: "Gói ngôn ngữ (.lproj)", icon: "globe", colorName: "green", bytes: lprojBytes, fileCount: lprojCount),
            StorageCategoryBucket(id: "other", title: "Dữ liệu & Tài nguyên khác", icon: "doc", colorName: "gray", bytes: otherBytes, fileCount: otherCount)
        ]
        .filter { $0.bytes > 0 }
        .sorted { $0.bytes > $1.bytes }

        let top30 = Array(allFiles.sorted { $0.sizeBytes > $1.sizeBytes }.prefix(30))
        return IPAStorageReport(
            totalBytes: totalBytes,
            totalFiles: totalFiles,
            buckets: rawBuckets,
            topHeavyFiles: top30
        )
    }
}

// MARK: - Minimalist UI: Multi-Workspace Projects View
struct WorkspaceProjectsView: View {
    let projectsStore: WorkspaceProjectsStore
    let workspace: IPAWorkspaceStore
    @Environment(\.dismiss) private var dismiss

    @State private var showSavePrompt = false
    @State private var saveNameInput = ""

    var body: some View {
        List {
            if let sum = workspace.summary {
                Section("Workspace đang mở") {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(sum.displayName)
                                .font(.subheadline.weight(.semibold))
                            Text("\(sum.bundleID) • v\(sum.version)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            saveNameInput = sum.displayName
                            showSavePrompt = true
                        } label: {
                            Label("Lưu", systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(StudioCompactPillButtonStyle(prominent: true, tint: .accentColor))
                        .disabled(projectsStore.isWorking)
                    }
                }
            }

            Section("Dự án đã lưu (\(projectsStore.projects.count))") {
                if projectsStore.projects.isEmpty {
                    ContentUnavailableView(
                        "Chưa có dự án nào",
                        systemImage: "square.stack.3d.up",
                        description: Text("Lưu IPA đang chỉnh sửa để chuyển qua lại giữa nhiều ứng dụng mà không mất tiến độ.")
                    )
                } else {
                    ForEach(projectsStore.projects) { proj in
                        Button {
                            projectsStore.loadProject(proj, into: workspace)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(proj.displayName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(proj.formattedDiskSize)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Text("\(proj.bundleID) • v\(proj.version)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Text("Lưu lúc: \(proj.savedAt.formatted(date: .abbreviated, time: .shortened)) • \(proj.totalFilesCount) tệp")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 2)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                projectsStore.deleteProject(proj)
                            } label: {
                                Label("Xóa", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Dự án Workspace")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Lưu Workspace hiện tại", isPresented: $showSavePrompt) {
            TextField("Tên dự án", text: $saveNameInput)
            Button("Lưu") {
                projectsStore.saveCurrentWorkspace(workspace, customName: saveNameInput)
            }
            Button("Hủy", role: .cancel) {}
        }
        .onAppear {
            projectsStore.reloadProjects()
        }
    }
}

// MARK: - Minimalist UI: PlugIns (.appex) Manager View
struct PlugInsManagerView: View {
    let store: IPAWorkspaceStore
    @State private var extensions: [AppExtensionItem] = []
    @State private var isLoading = true

    private var hasMismatchedIDs: Bool {
        extensions.contains(where: { !$0.isMatchingMainBundle })
    }

    var body: some View {
        List {
            if isLoading {
                ProgressView("Đang quét PlugIns...")
            } else if extensions.isEmpty {
                ContentUnavailableView(
                    "Không có PlugIns (.appex)",
                    systemImage: "checkmark.circle",
                    description: Text("Thư mục PlugIns trống — tối ưu sẵn cho tài khoản Free Apple ID.")
                )
            } else {
                Section {
                    if hasMismatchedIDs {
                        Button {
                            syncAllExtensionIDs()
                        } label: {
                            Label("Đồng bộ Bundle ID khớp App chính", systemImage: "arrow.triangle.2.circlepath")
                                .font(.subheadline.weight(.semibold))
                        }
                    }

                    Button(role: .destructive) {
                        store.removeFolderFromApp("PlugIns")
                        extensions = []
                    } label: {
                        Label("Xóa toàn bộ thư mục PlugIns", systemImage: "trash")
                    }
                } footer: {
                    Text("Khi nhân bản (Clone) app có Widget/Extension, các .appex bắt buộc có Bundle ID bắt đầu bằng Bundle ID app chính, hoặc xóa bớt các extension không cần thiết.")
                }

                Section("Danh sách Extension (\(extensions.count))") {
                    ForEach(extensions) { ext in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(ext.displayName)
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Text(ext.formattedSize)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Text(ext.bundleID)
                                .font(.caption2.monospaced())
                                .foregroundStyle(ext.isMatchingMainBundle ? Color.secondary : Color.orange)
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                Text(ext.shortExtensionType)
                                    .font(.system(size: 10, weight: .semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.purple.opacity(0.14), in: Capsule())
                                    .foregroundStyle(Color.purple)
                                if !ext.isMatchingMainBundle {
                                    Text("Lệch Bundle ID")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(Color.orange)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                removeSingleExtension(ext)
                            } label: {
                                Label("Xóa", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Quản lý PlugIns")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await reloadExtensions()
        }
    }

    private func reloadExtensions() async {
        guard let sum = store.summary else {
            isLoading = false
            return
        }
        let appURL = sum.appBundleURL
        let bid = sum.bundleID
        let found = await Task.detached(priority: .userInitiated) {
            AppExtensionInspector.scanPlugIns(in: appURL, mainBundleID: bid)
        }.value
        extensions = found
        isLoading = false
    }

    private func removeSingleExtension(_ ext: AppExtensionItem) {
        let target = ext.url
        let backupDir = store.undoBackupDir
        let name = ext.folderName
        Task {
            do {
                let step = try await Task.detached(priority: .userInitiated) {
                    let s = IPAWorkspaceStore.createUndoStep(label: "Xóa PlugIns/\(name)", for: [target], rootBackupDir: backupDir)
                    try FileManager.default.removeItem(at: target)
                    return s
                }.value
                store.pushUndoStep(step)
                store.changeLog.insert("✓ Đã xóa PlugIns/\(name)", at: 0)
                extensions.removeAll { $0.id == ext.id }
                store.refreshWorkspace()
                Haptics.light()
                store.showToast("Đã xóa \(name)")
            } catch {
                store.showToast(error.localizedDescription, isError: true)
            }
        }
    }

    private func syncAllExtensionIDs() {
        guard let sum = store.summary else { return }
        let appURL = sum.appBundleURL
        let bid = sum.bundleID
        let backupDir = store.undoBackupDir
        let plistTargets = extensions.map { $0.url.appendingPathComponent("Info.plist") }

        Task {
            do {
                let (step, logs) = try await Task.detached(priority: .userInitiated) {
                    let s = IPAWorkspaceStore.createUndoStep(label: "Đồng bộ PlugIns Bundle ID", for: plistTargets, rootBackupDir: backupDir)
                    let out = try AppExtensionInspector.syncExtensionBundleIDs(in: appURL, newMainBundleID: bid)
                    return (s, out)
                }.value
                store.pushUndoStep(step)
                for l in logs.reversed() { store.changeLog.insert(l, at: 0) }
                await reloadExtensions()
                store.refreshWorkspace()
                Haptics.success()
                store.showToast("Đã đồng bộ \(logs.count) Extension")
            } catch {
                Haptics.error()
                store.alertMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Minimalist UI: IPA Storage Breakdown & Slimmer View
struct IPAStorageBreakdownView: View {
    let store: IPAWorkspaceStore
    @State private var report: IPAStorageReport?
    @State private var isLoading = true

    var body: some View {
        List {
            if isLoading {
                ProgressView("Đang tính dung lượng từng thành phần...")
            } else if let rep = report {
                Section("Phân bổ dung lượng (\(rep.formattedTotal) • \(rep.totalFiles) tệp)") {
                    ForEach(rep.buckets) { bucket in
                        let ratio = rep.totalBytes > 0 ? Double(bucket.bytes) / Double(rep.totalBytes) : 0
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Label(bucket.title, systemImage: bucket.icon)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(bucket.tintColor)
                                Spacer()
                                Text("\(bucket.formattedSize) (\(Int(ratio * 100))%)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            ProgressView(value: ratio)
                                .tint(bucket.tintColor)
                        }
                        .padding(.vertical, 2)
                    }
                }

                Section("Top \(rep.topHeavyFiles.count) tệp nặng nhất (Vuốt để xóa)") {
                    ForEach(rep.topHeavyFiles) { file in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(file.url.lastPathComponent)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                Text(file.relativePath)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Text(file.formattedSize)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                deleteHeavyFile(file)
                            } label: {
                                Label("Xóa", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Phân tích Dung lượng")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await loadReport()
        }
    }

    private func loadReport() async {
        guard let sum = store.summary else {
            isLoading = false
            return
        }
        let appURL = sum.appBundleURL
        let execName = sum.executableName
        let res = await Task.detached(priority: .userInitiated) {
            IPAStorageAnalyzer.analyze(appBundleURL: appURL, mainExecutableName: execName)
        }.value
        report = res
        isLoading = false
    }

    private func deleteHeavyFile(_ file: HeavyFileEntry) {
        let target = file.url
        let backupDir = store.undoBackupDir
        let name = file.url.lastPathComponent

        Task {
            do {
                let step = try await Task.detached(priority: .userInitiated) {
                    let s = IPAWorkspaceStore.createUndoStep(label: "Xóa tệp nặng \(name)", for: [target], rootBackupDir: backupDir)
                    try FileManager.default.removeItem(at: target)
                    return s
                }.value
                store.pushUndoStep(step)
                store.changeLog.insert("✓ Đã xóa tệp nặng: \(file.relativePath)", at: 0)
                store.refreshWorkspace()
                await loadReport()
                Haptics.light()
                store.showToast("Đã xóa \(name) (giảm \(file.formattedSize))")
            } catch {
                store.showToast(error.localizedDescription, isError: true)
            }
        }
    }
}

// ============================================================================
// TUEEHUB IPA STUDIO v8.0 — MODULE F: MOD RECIPES ENGINE, LIVE BASELINE DIFF,
// FULL-IPA CONTENT GREP & LOCALIZATION (.STRINGS) VISUAL EDITOR
// ============================================================================

// MARK: - Mod Automation Recipes (1-Tap Reusable Patch Pipelines + JSON Share/Import)
struct ModRecipe: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    var detail: String
    var icon: String
    var isBuiltIn: Bool
    var stripLocalizations: Bool
    var syncPlugInsBundleID: Bool
    var actions: [AIPatchAction]
    var createdAt: Date

    static let builtInDefaults: [ModRecipe] = [
        ModRecipe(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111101") ?? UUID(),
            name: "Chuẩn Sideload Free Apple ID",
            detail: "Xóa PlugIns, Watch, _CodeSignature; bật FileSharing và gỡ UISupportedDevices.",
            icon: "wand.and.stars",
            isBuiltIn: true,
            stripLocalizations: false,
            syncPlugInsBundleID: false,
            actions: [
                AIPatchAction(type: "delete_path", key: nil, value: nil, valueType: nil, path: "PlugIns", content: nil, find: nil, replace: nil, note: "Xóa PlugIns"),
                AIPatchAction(type: "delete_path", key: nil, value: nil, valueType: nil, path: "Watch", content: nil, find: nil, replace: nil, note: "Xóa Watch"),
                AIPatchAction(type: "delete_path", key: nil, value: nil, valueType: nil, path: "_CodeSignature", content: nil, find: nil, replace: nil, note: "Xóa chữ ký cũ"),
                AIPatchAction(type: "set_plist", key: "UIFileSharingEnabled", value: "true", valueType: "bool", path: nil, content: nil, find: nil, replace: nil, note: "Bật FileSharing"),
                AIPatchAction(type: "set_plist", key: "LSSupportsOpeningDocumentsInPlace", value: "true", valueType: "bool", path: nil, content: nil, find: nil, replace: nil, note: "Mở trực tiếp từ Tệp"),
                AIPatchAction(type: "delete_plist", key: "UISupportedDevices", value: nil, valueType: nil, path: nil, content: nil, find: nil, replace: nil, note: "Gỡ giới hạn thiết bị")
            ],
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        ),
        ModRecipe(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111102") ?? UUID(),
            name: "Siêu gọn dung lượng + Sideload",
            detail: "Dọn PlugIns/Watch, xóa ngôn ngữ thừa (chỉ giữ Anh + Việt), bật FileSharing.",
            icon: "arrow.down.right.and.arrow.up.left",
            isBuiltIn: true,
            stripLocalizations: true,
            syncPlugInsBundleID: false,
            actions: [
                AIPatchAction(type: "delete_path", key: nil, value: nil, valueType: nil, path: "PlugIns", content: nil, find: nil, replace: nil, note: "Xóa PlugIns"),
                AIPatchAction(type: "delete_path", key: nil, value: nil, valueType: nil, path: "Watch", content: nil, find: nil, replace: nil, note: "Xóa Watch"),
                AIPatchAction(type: "set_plist", key: "UIFileSharingEnabled", value: "true", valueType: "bool", path: nil, content: nil, find: nil, replace: nil, note: "Bật FileSharing"),
                AIPatchAction(type: "delete_plist", key: "UISupportedDevices", value: nil, valueType: nil, path: nil, content: nil, find: nil, replace: nil, note: "Gỡ giới hạn thiết bị")
            ],
            createdAt: Date(timeIntervalSince1970: 1_700_000_001)
        ),
        ModRecipe(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111103") ?? UUID(),
            name: "Mở khóa iPad + Tương thích iOS 14",
            detail: "Hạ MinimumOSVersion xuống 14.0, mở UIDeviceFamily [1, 2], tắt bắt buộc full screen.",
            icon: "ipad.and.iphone",
            isBuiltIn: true,
            stripLocalizations: false,
            syncPlugInsBundleID: false,
            actions: [
                AIPatchAction(type: "set_plist", key: "MinimumOSVersion", value: "14.0", valueType: "string", path: nil, content: nil, find: nil, replace: nil, note: "Hạ MinOS"),
                AIPatchAction(type: "set_plist", key: "UIDeviceFamily", value: "1, 2", valueType: "array_int", path: nil, content: nil, find: nil, replace: nil, note: "Hỗ trợ iPhone + iPad"),
                AIPatchAction(type: "set_plist", key: "UIRequiresFullScreen", value: "false", valueType: "bool", path: nil, content: nil, find: nil, replace: nil, note: "Hỗ trợ đa nhiệm iPad"),
                AIPatchAction(type: "delete_plist", key: "UISupportedDevices", value: nil, valueType: nil, path: nil, content: nil, find: nil, replace: nil, note: "Gỡ giới hạn thiết bị")
            ],
            createdAt: Date(timeIntervalSince1970: 1_700_000_002)
        ),
        ModRecipe(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111104") ?? UUID(),
            name: "Vượt ép cập nhật (v99.9.9) + Tắt hạn chế",
            detail: "Đặt Version 99.9.9 (99999) và bật UIFileSharingEnabled.",
            icon: "arrow.up.forward.circle",
            isBuiltIn: true,
            stripLocalizations: false,
            syncPlugInsBundleID: false,
            actions: [
                AIPatchAction(type: "set_plist", key: "CFBundleShortVersionString", value: "99.9.9", valueType: "string", path: nil, content: nil, find: nil, replace: nil, note: "Giả lập Version"),
                AIPatchAction(type: "set_plist", key: "CFBundleVersion", value: "99999", valueType: "string", path: nil, content: nil, find: nil, replace: nil, note: "Giả lập Build"),
                AIPatchAction(type: "set_plist", key: "UIFileSharingEnabled", value: "true", valueType: "bool", path: nil, content: nil, find: nil, replace: nil, note: "Bật FileSharing")
            ],
            createdAt: Date(timeIntervalSince1970: 1_700_000_003)
        )
    ]
}

@Observable
@MainActor
final class ModRecipeStore {
    var customRecipes: [ModRecipe] = []
    @ObservationIgnored var onNotifyToast: ((String, Bool) -> Void)?

    var allRecipes: [ModRecipe] {
        ModRecipe.builtInDefaults + customRecipes
    }

    nonisolated private static var recipesFileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("CustomModRecipes_v8.json")
    }

    init() {
        loadCustomRecipes()
    }

    func loadCustomRecipes() {
        Task {
            let loaded = await Task.detached(priority: .utility) { () -> [ModRecipe] in
                guard let data = try? Data(contentsOf: Self.recipesFileURL) else { return [] }
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                return (try? decoder.decode([ModRecipe].self, from: data)) ?? []
            }.value
            customRecipes = loaded
        }
    }

    private func persist() {
        let copy = customRecipes
        Task.detached(priority: .utility) {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted]
            if let data = try? encoder.encode(copy) {
                try? data.write(to: Self.recipesFileURL, options: .atomic)
            }
        }
    }

    func saveRecipe(_ recipe: ModRecipe) {
        if let idx = customRecipes.firstIndex(where: { $0.id == recipe.id }) {
            customRecipes[idx] = recipe
        } else {
            customRecipes.insert(recipe, at: 0)
        }
        persist()
        Haptics.success()
        onNotifyToast?("Đã lưu công thức \"\(recipe.name)\"", false)
    }

    func deleteRecipe(_ recipe: ModRecipe) {
        guard !recipe.isBuiltIn else { return }
        customRecipes.removeAll { $0.id == recipe.id }
        persist()
        Haptics.light()
        onNotifyToast?("Đã xóa công thức \"\(recipe.name)\"", false)
    }

    func exportRecipeJSON(_ recipe: ModRecipe) -> String? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(recipe) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func importRecipeFromJSON(_ rawJSON: String) {
        let trimmed = rawJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8) else {
            onNotifyToast?("Chuỗi JSON không hợp lệ", true)
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            var decoded = try decoder.decode(ModRecipe.self, from: data)
            decoded = ModRecipe(
                id: UUID(),
                name: decoded.name,
                detail: decoded.detail,
                icon: decoded.icon.isEmpty ? "wand.and.stars" : decoded.icon,
                isBuiltIn: false,
                stripLocalizations: decoded.stripLocalizations,
                syncPlugInsBundleID: decoded.syncPlugInsBundleID,
                actions: decoded.actions,
                createdAt: Date()
            )
            saveRecipe(decoded)
        } catch {
            // Hỗ trợ nhập trực tiếp JSON dạng AIPatchEnvelope từ AI Studio
            if let env = try? JSONDecoder().decode(AIPatchEnvelope.self, from: data), !env.actions.isEmpty {
                let converted = ModRecipe(
                    id: UUID(),
                    name: env.summary ?? "Công thức từ AI Patch",
                    detail: "Nhập từ khối ipa_patch (\(env.actions.count) bước).",
                    icon: "sparkles",
                    isBuiltIn: false,
                    stripLocalizations: false,
                    syncPlugInsBundleID: false,
                    actions: env.actions,
                    createdAt: Date()
                )
                saveRecipe(converted)
            } else {
                Haptics.error()
                onNotifyToast?("Không giải mã được JSON công thức: \(error.localizedDescription)", true)
            }
        }
    }

    func execute(_ recipe: ModRecipe, on workspace: IPAWorkspaceStore) {
        guard let sum = workspace.summary else {
            onNotifyToast?("Hãy mở một file .ipa trước khi chạy công thức.", true)
            return
        }

        let appBundle = sum.appBundleURL
        let wsRoot = sum.workspaceRoot
        let backupDir = workspace.undoBackupDir
        let actions = recipe.actions
        let stripLproj = recipe.stripLocalizations
        let syncPlugIns = recipe.syncPlugInsBundleID
        let label = "Công thức: \(recipe.name)"

        workspace.isBusy = true
        workspace.busyTitle = "Đang chạy \(recipe.name)"
        workspace.busyProgress = 0.35
        workspace.busyDetail = "Tạo bản sao lưu Undo & áp dụng thay đổi..."

        Task {
            let (step, logs) = await Task.detached(priority: .userInitiated) { () -> (UndoStep?, [String]) in
                var targets = AIPatchEngine.targetURLs(for: actions, appBundleURL: appBundle, workspaceRoot: wsRoot)
                let removableLproj = stripLproj ? LocalizationCleaner.removableURLs(in: appBundle) : []
                for u in removableLproj where !targets.contains(u) { targets.append(u) }

                let plugIns = syncPlugIns ? AppExtensionInspector.scanPlugIns(in: appBundle, mainBundleID: sum.bundleID) : []
                for ext in plugIns {
                    let pURL = ext.url.appendingPathComponent("Info.plist")
                    if !targets.contains(pURL) { targets.append(pURL) }
                }

                let undoStep = IPAWorkspaceStore.createUndoStep(label: label, for: targets, rootBackupDir: backupDir)
                var allLogs = AIPatchEngine.apply(actions: actions, appBundleURL: appBundle, workspaceRoot: wsRoot)

                if stripLproj && !removableLproj.isEmpty {
                    var removedCount = 0
                    for u in removableLproj {
                        if (try? FileManager.default.removeItem(at: u)) != nil { removedCount += 1 }
                    }
                    allLogs.append("✓ Đã dọn \(removedCount) gói ngôn ngữ .lproj")
                }

                if syncPlugIns {
                    let freshBID = (PlistHelper.readDict(url: sum.infoPlistURL)?["CFBundleIdentifier"] as? String) ?? sum.bundleID
                    if let syncLogs = try? AppExtensionInspector.syncExtensionBundleIDs(in: appBundle, newMainBundleID: freshBID) {
                        allLogs.append(contentsOf: syncLogs)
                    }
                }
                return (undoStep, allLogs)
            }.value

            workspace.pushUndoStep(step)
            for l in logs.reversed() { workspace.changeLog.insert(l, at: 0) }
            workspace.isBusy = false
            workspace.refreshWorkspace()
            Haptics.success()
            workspace.showToast("Đã hoàn tất công thức \"\(recipe.name)\"")
        }
    }
}

// MARK: - Baseline Snapshot & Live Workspace Diff Engine
struct IPABaselineSnapshot: Codable, Sendable {
    let capturedAt: Date
    let files: [String: Int64]
    let infoPlistFlat: [String: String]
}

struct PlistKeyDiffItem: Identifiable, Hashable, Sendable {
    var id: String { key }
    let key: String
    let oldValue: String?
    let newValue: String?
}

struct IPAWorkspaceDiffReport: Sendable {
    let addedFiles: [String]
    let deletedFiles: [String]
    let modifiedFiles: [String]
    let plistDiffs: [PlistKeyDiffItem]

    var totalChanges: Int {
        addedFiles.count + deletedFiles.count + modifiedFiles.count + plistDiffs.count
    }
}

enum IPADiffEngine {
    static func snapshotFileURL(workspaceRoot: URL) -> URL {
        workspaceRoot.appendingPathComponent(".tueehub_baseline_v8.json")
    }

    static func flattenPlist(_ dict: [String: Any]) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in dict {
            if let s = v as? String {
                out[k] = s
            } else if let num = v as? NSNumber {
                if CFGetTypeID(num) == CFBooleanGetTypeID() {
                    out[k] = num.boolValue ? "true" : "false"
                } else {
                    out[k] = "\(num)"
                }
            } else if let arr = v as? [Any] {
                out[k] = "[\(arr.count) mục] \(arr.prefix(4).map { "\($0)" }.joined(separator: ", "))"
            } else if let sub = v as? [String: Any] {
                out[k] = "{\(sub.count) khóa}"
            } else {
                out[k] = "\(v)"
            }
        }
        return out
    }

    static func captureBaseline(appBundleURL: URL, workspaceRoot: URL) {
        let fm = FileManager.default
        let rootPath = appBundleURL.standardizedFileURL.path
        var files: [String: Int64] = [:]

        if let e = fm.enumerator(at: appBundleURL, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) {
            for case let url as URL in e {
                let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                if vals?.isDirectory == true { continue }
                let std = url.standardizedFileURL.path
                guard std.hasPrefix(rootPath) else { continue }
                var rel = String(std.dropFirst(rootPath.count))
                if rel.hasPrefix("/") { rel.removeFirst() }
                if !rel.isEmpty {
                    files[rel] = Int64(vals?.fileSize ?? 0)
                }
            }
        }

        let infoURL = appBundleURL.appendingPathComponent("Info.plist")
        let plistDict = PlistHelper.readDict(url: infoURL) ?? [:]
        let snap = IPABaselineSnapshot(
            capturedAt: Date(),
            files: files,
            infoPlistFlat: flattenPlist(plistDict)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(snap) {
            try? data.write(to: snapshotFileURL(workspaceRoot: workspaceRoot), options: .atomic)
        }
    }

    static func computeDiff(appBundleURL: URL, workspaceRoot: URL) -> IPAWorkspaceDiffReport? {
        let snapURL = snapshotFileURL(workspaceRoot: workspaceRoot)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: snapURL),
              let baseline = try? decoder.decode(IPABaselineSnapshot.self, from: data) else {
            return nil
        }

        let fm = FileManager.default
        let rootPath = appBundleURL.standardizedFileURL.path
        var currentFiles: [String: Int64] = [:]

        if let e = fm.enumerator(at: appBundleURL, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) {
            for case let url as URL in e {
                let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                if vals?.isDirectory == true { continue }
                let std = url.standardizedFileURL.path
                guard std.hasPrefix(rootPath) else { continue }
                var rel = String(std.dropFirst(rootPath.count))
                if rel.hasPrefix("/") { rel.removeFirst() }
                if !rel.isEmpty {
                    currentFiles[rel] = Int64(vals?.fileSize ?? 0)
                }
            }
        }

        var added: [String] = []
        var deleted: [String] = []
        var modified: [String] = []

        for (path, curSize) in currentFiles {
            if let oldSize = baseline.files[path] {
                if oldSize != curSize { modified.append(path) }
            } else {
                added.append(path)
            }
        }
        for path in baseline.files.keys where currentFiles[path] == nil {
            deleted.append(path)
        }

        let curPlist = flattenPlist(PlistHelper.readDict(url: appBundleURL.appendingPathComponent("Info.plist")) ?? [:])
        let allKeys = Set(baseline.infoPlistFlat.keys).union(curPlist.keys).sorted()
        var plistDiffs: [PlistKeyDiffItem] = []

        for k in allKeys {
            let oldV = baseline.infoPlistFlat[k]
            let newV = curPlist[k]
            if oldV != newV {
                plistDiffs.append(PlistKeyDiffItem(key: k, oldValue: oldV, newValue: newV))
            }
        }

        return IPAWorkspaceDiffReport(
            addedFiles: added.sorted(),
            deletedFiles: deleted.sorted(),
            modifiedFiles: modified.sorted(),
            plistDiffs: plistDiffs
        )
    }
}

// MARK: - Full-IPA Content Grep Engine (Search inside text/json/plist/strings/xml)
struct ContentGrepMatch: Identifiable, Hashable, Sendable {
    var id: String { "\(relativePath):\(lineNumber)" }
    let fileURL: URL
    let relativePath: String
    let fileName: String
    let fileSizeBytes: Int64
    let lineNumber: Int
    let snippet: String
}

enum IPAContentGrepEngine {
    private static let searchableExts: Set<String> = [
        "plist", "strings", "json", "txt", "xml", "entitlements",
        "cfg", "ini", "lua", "luau", "js", "html", "css", "md", "yaml", "yml"
    ]

    static func grep(
        in appBundleURL: URL,
        query: String,
        caseSensitive: Bool = false,
        maxMatches: Int = 150
    ) -> [ContentGrepMatch] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return [] }

        let fm = FileManager.default
        let rootPath = appBundleURL.standardizedFileURL.path
        guard let enumerator = fm.enumerator(
            at: appBundleURL,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]
        ) else { return [] }

        var results: [ContentGrepMatch] = []
        let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]

        for case let url as URL in enumerator {
            if results.count >= maxMatches { break }
            let ext = url.pathExtension.lowercased()
            guard searchableExts.contains(ext) else { continue }

            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if vals?.isDirectory == true { continue }
            let sz = Int64(vals?.fileSize ?? 0)
            guard sz > 0 && sz <= 1_500_000 else { continue }

            let content: String?
            if ext == "plist" || ext == "strings" {
                content = PlistHelper.plistToXMLString(url: url)
                    ?? (try? String(contentsOf: url, encoding: .utf8))
                    ?? (try? String(contentsOf: url, encoding: .utf16))
            } else {
                content = try? String(contentsOf: url, encoding: .utf8)
            }
            guard let text = content, text.range(of: q, options: options) != nil else { continue }

            let stdPath = url.standardizedFileURL.path
            var rel = stdPath
            if stdPath.hasPrefix(rootPath) {
                rel = String(stdPath.dropFirst(rootPath.count))
                if rel.hasPrefix("/") { rel.removeFirst() }
            }

            let lines = text.components(separatedBy: .newlines)
            var fileHits = 0
            for (idx, line) in lines.enumerated() {
                if line.range(of: q, options: options) != nil {
                    let cleanSnippet = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    results.append(ContentGrepMatch(
                        fileURL: url,
                        relativePath: rel,
                        fileName: url.lastPathComponent,
                        fileSizeBytes: sz,
                        lineNumber: idx + 1,
                        snippet: String(cleanSnippet.prefix(160))
                    ))
                    fileHits += 1
                    if fileHits >= 4 || results.count >= maxMatches { break }
                }
            }
        }
        return results
    }
}

// MARK: - Localization (.strings) Visual Key-Value Parser & Editor
struct StringsEntryItem: Identifiable, Hashable, Sendable {
    let id: UUID
    var key: String
    var value: String

    init(id: UUID = UUID(), key: String, value: String) {
        self.id = id
        self.key = key
        self.value = value
    }
}

enum StringsFileCodec {
    static func load(url: URL) throws -> [StringsEntryItem] {
        let data = try Data(contentsOf: url)
        // PropertyListSerialization natively reads binary, XML, AND ASCII OpenStep `.strings`!
        if let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
            return dict.keys
                .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                .map { StringsEntryItem(key: $0, value: "\(dict[$0] ?? "")") }
        }
        // Fallback manual UTF-8/UTF-16 parser
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) ?? ""
        var entries: [StringsEntryItem] = []
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("\""), let eqRange = trimmed.range(of: "\" = \"") else { continue }
            let key = String(trimmed[trimmed.index(after: trimmed.startIndex)..<eqRange.lowerBound])
            var val = String(trimmed[eqRange.upperBound...])
            if val.hasSuffix("\";") { val.removeLast(2) }
            else if val.hasSuffix("\"") { val.removeLast() }
            entries.append(StringsEntryItem(key: key, value: val))
        }
        return entries
    }

    static func save(_ entries: [StringsEntryItem], to url: URL) throws {
        var dict: [String: String] = [:]
        for item in entries {
            let k = item.key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !k.isEmpty { dict[k] = item.value }
        }
        let xmlData = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        try xmlData.write(to: url, options: .atomic)
    }
}

// MARK: - Minimalist UI: Mod Recipes View & Editor
struct ModRecipesView: View {
    let recipeStore: ModRecipeStore
    let workspace: IPAWorkspaceStore

    @State private var showCreateSheet = false
    @State private var showImportAlert = false
    @State private var importJSONText = ""

    var body: some View {
        List {
            Section("Công thức chuẩn sẵn có") {
                ForEach(ModRecipe.builtInDefaults) { recipe in
                    recipeRow(recipe)
                }
            }

            Section("Công thức của bạn (\(recipeStore.customRecipes.count))") {
                if recipeStore.customRecipes.isEmpty {
                    Text("Bấm dấu + phía trên để tự tạo hoặc dán JSON công thức từ AI Studio.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(recipeStore.customRecipes) { recipe in
                        recipeRow(recipe)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    recipeStore.deleteRecipe(recipe)
                                } label: {
                                    Label("Xóa", systemImage: "trash")
                                }
                            }
                    }
                }
            }
        }
        .navigationTitle("Công thức Mod")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        Haptics.light()
                        showCreateSheet = true
                    } label: {
                        Label("Tạo công thức mới", systemImage: "plus")
                    }

                    Button {
                        Haptics.light()
                        importJSONText = UIPasteboard.general.string ?? ""
                        showImportAlert = true
                    } label: {
                        Label("Nhập từ JSON / Clipboard", systemImage: "doc.on.clipboard")
                    }
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(isPresented: $showCreateSheet) {
            ModRecipeCreateSheet(recipeStore: recipeStore)
        }
        .sheet(isPresented: $showImportAlert) {
            NavigationStack {
                Form {
                    Section("Dán JSON công thức hoặc khối ipa_patch") {
                        TextEditor(text: $importJSONText)
                            .font(.caption.monospaced())
                            .frame(minHeight: 220)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                }
                .navigationTitle("Nhập Công thức JSON")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Hủy") { showImportAlert = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Nhập") {
                            recipeStore.importRecipeFromJSON(importJSONText)
                            showImportAlert = false
                        }
                        .disabled(importJSONText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
    }

    private func recipeRow(_ recipe: ModRecipe) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: recipe.icon)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 28)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                Text(recipe.name)
                    .font(.subheadline.weight(.semibold))
                Text(recipe.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("\(recipe.actions.count) lệnh\(recipe.stripLocalizations ? " • Dọn .lproj" : "")\(recipe.syncPlugInsBundleID ? " • Đồng bộ PlugIns" : "")")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 6)

            Button("Chạy") {
                recipeStore.execute(recipe, on: workspace)
            }
            .buttonStyle(StudioCompactPillButtonStyle(prominent: true, tint: .accentColor))
            .disabled(workspace.summary == nil)
        }
        .padding(.vertical, 3)
        .contextMenu {
            Button {
                if let json = recipeStore.exportRecipeJSON(recipe) {
                    UIPasteboard.general.string = json
                    Haptics.light()
                    workspace.showToast("Đã sao chép JSON công thức")
                }
            } label: {
                Label("Sao chép JSON chia sẻ", systemImage: "square.and.arrow.up")
            }
        }
    }
}

private struct ModRecipeCreateSheet: View {
    let recipeStore: ModRecipeStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var detail = ""
    @State private var stripLproj = false
    @State private var syncPlugIns = false
    @State private var actions: [AIPatchAction] = []

    @State private var stepType = "set_plist"
    @State private var stepKey = ""
    @State private var stepValue = ""
    @State private var stepValueType = "string"
    @State private var stepPath = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Thông tin công thức") {
                    TextField("Tên công thức (vd: Mod Game Cá Nhân)", text: $name)
                    TextField("Mô tả ngắn", text: $detail)
                    Toggle("Tự động xóa ngôn ngữ thừa (.lproj)", isOn: $stripLproj)
                    Toggle("Đồng bộ Bundle ID PlugIns", isOn: $syncPlugIns)
                }

                Section("Thêm bước thao tác") {
                    Picker("Loại lệnh", selection: $stepType) {
                        Text("Sửa Info.plist (set_plist)").tag("set_plist")
                        Text("Xóa key Info.plist (delete_plist)").tag("delete_plist")
                        Text("Xóa tệp/thư mục (delete_path)").tag("delete_path")
                    }

                    if stepType == "set_plist" || stepType == "delete_plist" {
                        TextField("Tên key (vd: UIFileSharingEnabled)", text: $stepKey)
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    if stepType == "set_plist" {
                        TextField("Giá trị (vd: true)", text: $stepValue)
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Picker("Kiểu giá trị", selection: $stepValueType) {
                            Text("String").tag("string")
                            Text("Bool").tag("bool")
                            Text("Int").tag("int")
                            Text("Array Int").tag("array_int")
                        }
                    }
                    if stepType == "delete_path" {
                        TextField("Đường dẫn trong .app (vd: PlugIns)", text: $stepPath)
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    Button("Thêm bước này") {
                        let act = AIPatchAction(
                            type: stepType,
                            key: stepKey.isEmpty ? nil : stepKey,
                            value: stepValue.isEmpty ? nil : stepValue,
                            valueType: stepType == "set_plist" ? stepValueType : nil,
                            path: stepPath.isEmpty ? nil : stepPath,
                            content: nil,
                            find: nil,
                            replace: nil,
                            note: nil
                        )
                        actions.append(act)
                        stepKey = ""
                        stepValue = ""
                        stepPath = ""
                        Haptics.light()
                    }
                    .disabled(
                        (stepType == "set_plist" && (stepKey.isEmpty || stepValue.isEmpty))
                        || (stepType == "delete_plist" && stepKey.isEmpty)
                        || (stepType == "delete_path" && stepPath.isEmpty)
                    )
                }

                if !actions.isEmpty {
                    Section("Các bước đã thêm (\(actions.count))") {
                        ForEach(actions) { act in
                            Text(act.displayTitle)
                                .font(.caption.monospaced())
                        }
                        .onDelete { offsets in
                            actions.remove(atOffsets: offsets)
                        }
                    }
                }
            }
            .navigationTitle("Tạo Công thức Mod")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Hủy") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Lưu") {
                        let recipe = ModRecipe(
                            id: UUID(),
                            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                            detail: detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? "\(actions.count) bước tự động"
                                : detail.trimmingCharacters(in: .whitespacesAndNewlines),
                            icon: "wand.and.stars",
                            isBuiltIn: false,
                            stripLocalizations: stripLproj,
                            syncPlugInsBundleID: syncPlugIns,
                            actions: actions,
                            createdAt: Date()
                        )
                        recipeStore.saveRecipe(recipe)
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (actions.isEmpty && !stripLproj && !syncPlugIns))
                }
            }
        }
    }
}

// MARK: - Minimalist UI: Workspace Live Diff Viewer
struct IPADiffViewer: View {
    let store: IPAWorkspaceStore
    @State private var report: IPAWorkspaceDiffReport?
    @State private var isLoading = true

    var body: some View {
        List {
            if isLoading {
                ProgressView("Đang so sánh với bản gốc lúc nhập...")
            } else if let rep = report {
                if rep.totalChanges == 0 {
                    ContentUnavailableView(
                        "Chưa có thay đổi nào",
                        systemImage: "checkmark.seal",
                        description: Text("Gói IPA hiện tại giống hệt bản gốc lúc bạn mới giải nén.")
                    )
                } else {
                    if !rep.plistDiffs.isEmpty {
                        Section("Thay đổi Info.plist (\(rep.plistDiffs.count) khóa)") {
                            ForEach(rep.plistDiffs) { item in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.key)
                                        .font(.caption.weight(.bold).monospaced())
                                    if let old = item.oldValue {
                                        Text("- \(old)")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(Color.red)
                                    }
                                    if let new = item.newValue {
                                        Text("+ \(new)")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(Color.green)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }

                    if !rep.addedFiles.isEmpty {
                        Section("Tệp đã thêm mới (\(rep.addedFiles.count))") {
                            ForEach(rep.addedFiles.prefix(80), id: \.self) { path in
                                Text("+ \(path)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(Color.green)
                            }
                        }
                    }

                    if !rep.modifiedFiles.isEmpty {
                        Section("Tệp đã chỉnh sửa (\(rep.modifiedFiles.count))") {
                            ForEach(rep.modifiedFiles.prefix(80), id: \.self) { path in
                                Text("~ \(path)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(Color.orange)
                            }
                        }
                    }

                    if !rep.deletedFiles.isEmpty {
                        Section("Tệp đã xóa (\(rep.deletedFiles.count))") {
                            ForEach(rep.deletedFiles.prefix(80), id: \.self) { path in
                                Text("- \(path)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(Color.red)
                            }
                        }
                    }
                }
            } else {
                ContentUnavailableView(
                    "Chưa có mốc so sánh gốc",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("Bấm nút bên dưới để chụp mốc trạng thái hiện tại làm bản gốc so sánh.")
                )
            }
        }
        .navigationTitle("So sánh thay đổi (Diff)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Đặt lại mốc") {
                    guard let sum = store.summary else { return }
                    let appURL = sum.appBundleURL
                    let wsRoot = sum.workspaceRoot
                    Task {
                        await Task.detached(priority: .userInitiated) {
                            IPADiffEngine.captureBaseline(appBundleURL: appURL, workspaceRoot: wsRoot)
                        }.value
                        await compute()
                        Haptics.light()
                        store.showToast("Đã cập nhật mốc so sánh hiện tại")
                    }
                }
            }
        }
        .task {
            await compute()
        }
    }

    private func compute() async {
        guard let sum = store.summary else {
            isLoading = false
            return
        }
        isLoading = true
        let appURL = sum.appBundleURL
        let wsRoot = sum.workspaceRoot
        let res = await Task.detached(priority: .userInitiated) {
            IPADiffEngine.computeDiff(appBundleURL: appURL, workspaceRoot: wsRoot)
        }.value
        report = res
        isLoading = false
    }
}

// MARK: - Minimalist UI: Full-IPA Content Grep View
struct IPAContentGrepView: View {
    let store: IPAWorkspaceStore

    @State private var queryText = ""
    @State private var caseSensitive = false
    @State private var matches: [ContentGrepMatch] = []
    @State private var isSearching = false
    @State private var hasSearched = false

    var body: some View {
        List {
            Section {
                HStack(spacing: 8) {
                    TextField("Tìm chuỗi bên trong mọi tệp text/plist/json...", text: $queryText)
                        .font(.subheadline.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { runGrep() }

                    Button(isSearching ? "..." : "Tìm") {
                        runGrep()
                    }
                    .buttonStyle(StudioCompactPillButtonStyle(prominent: true, tint: .accentColor))
                    .disabled(isSearching || queryText.trimmingCharacters(in: .whitespaces).count < 2)
                }
                Toggle("Phân biệt hoa / thường", isOn: $caseSensitive)
            }

            if isSearching {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Đang quét nội dung các tệp trong .app...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if hasSearched && matches.isEmpty {
                ContentUnavailableView(
                    "Không tìm thấy",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("Không có tệp text/plist/json nào chứa chuỗi \"\(queryText)\".")
                )
            } else if !matches.isEmpty {
                Section("Tìm thấy \(matches.count) vị trí") {
                    ForEach(matches) { m in
                        NavigationLink {
                            FileDetailEditorView(
                                node: IPAFileNode(
                                    url: m.fileURL,
                                    name: m.fileName,
                                    relativePath: m.relativePath,
                                    isDirectory: false,
                                    sizeBytes: m.fileSizeBytes
                                ),
                                store: store
                            )
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(m.relativePath)
                                        .font(.caption.weight(.semibold).monospaced())
                                        .lineLimit(1)
                                    Spacer()
                                    Text("Dòng \(m.lineNumber)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tint)
                                }
                                Text(m.snippet)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
        }
        .navigationTitle("Tìm nội dung trong IPA")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func runGrep() {
        guard let sum = store.summary else { return }
        let q = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return }
        isSearching = true
        hasSearched = true
        let appURL = sum.appBundleURL
        let cs = caseSensitive

        Task {
            let found = await Task.detached(priority: .userInitiated) {
                IPAContentGrepEngine.grep(in: appURL, query: q, caseSensitive: cs)
            }.value
            matches = found
            isSearching = false
            Haptics.light()
        }
    }
}

// MARK: - Minimalist UI: Localization (.strings) Visual Editor
struct StringsFileEditorView: View {
    let fileURL: URL
    let store: IPAWorkspaceStore

    @State private var entries: [StringsEntryItem] = []
    @State private var searchText = ""
    @State private var isLoading = true
    @State private var hasChanges = false
    @State private var editingItem: StringsEntryItem?
    @State private var editValueText = ""
    @State private var showAddKeyAlert = false
    @State private var newKeyText = ""
    @State private var newValText = ""

    private var displayed: [StringsEntryItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return entries }
        return entries.filter {
            $0.key.localizedCaseInsensitiveContains(q) || $0.value.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        List {
            if isLoading {
                ProgressView("Đang đọc tệp ngôn ngữ...")
            } else if displayed.isEmpty {
                ContentUnavailableView(
                    "Không có chuỗi nào",
                    systemImage: "character.book.closed",
                    description: Text("Tệp trống hoặc không khớp từ khóa tìm kiếm.")
                )
            } else {
                Section("\(displayed.count) chuỗi bản dịch") {
                    ForEach(displayed) { item in
                        Button {
                            editingItem = item
                            editValueText = item.value
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.key)
                                    .font(.caption.weight(.semibold).monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Text(item.value)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .lineLimit(3)
                            }
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                    }
                    .onDelete { offsets in
                        let toDelete = offsets.map { displayed[$0].id }
                        entries.removeAll { toDelete.contains($0.id) }
                        hasChanges = true
                        Haptics.light()
                    }
                }
            }
        }
        .navigationTitle("Dịch: \(fileURL.lastPathComponent)")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Tìm key hoặc chữ hiển thị...")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    newKeyText = ""
                    newValText = ""
                    showAddKeyAlert = true
                } label: {
                    Image(systemName: "plus")
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Lưu") { saveAll() }
                    .disabled(!hasChanges)
            }
        }
        .alert("Sửa bản dịch", isPresented: Binding(
            get: { editingItem != nil },
            set: { if !$0 { editingItem = nil } }
        )) {
            TextField("Nội dung hiển thị", text: $editValueText)
            Button("Cập nhật") {
                if let item = editingItem, let idx = entries.firstIndex(where: { $0.id == item.id }) {
                    entries[idx].value = editValueText
                    hasChanges = true
                    Haptics.light()
                }
                editingItem = nil
            }
            Button("Hủy", role: .cancel) { editingItem = nil }
        } message: {
            Text(editingItem?.key ?? "")
        }
        .alert("Thêm chuỗi mới", isPresented: $showAddKeyAlert) {
            TextField("Key", text: $newKeyText)
                .textInputAutocapitalization(.never)
            TextField("Giá trị hiển thị", text: $newValText)
            Button("Thêm") {
                let k = newKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !k.isEmpty else { return }
                entries.insert(StringsEntryItem(key: k, value: newValText), at: 0)
                hasChanges = true
                Haptics.light()
            }
            Button("Hủy", role: .cancel) {}
        }
        .task {
            let url = fileURL
            let loaded = (try? await Task.detached(priority: .userInitiated) {
                try StringsFileCodec.load(url: url)
            }.value) ?? []
            entries = loaded
            isLoading = false
        }
    }

    private func saveAll() {
        let target = fileURL
        let list = entries
        let backupDir = store.undoBackupDir
        let label = "Sửa bản dịch \(fileURL.lastPathComponent)"

        Task {
            do {
                let step = try await Task.detached(priority: .userInitiated) {
                    let s = IPAWorkspaceStore.createUndoStep(label: label, for: [target], rootBackupDir: backupDir)
                    try StringsFileCodec.save(list, to: target)
                    return s
                }.value
                store.pushUndoStep(step)
                hasChanges = false
                store.changeLog.insert("✓ \(label)", at: 0)
                Haptics.success()
                store.showToast("Đã lưu \(fileURL.lastPathComponent)")
            } catch {
                Haptics.error()
                store.alertMessage = "Lỗi lưu .strings: \(error.localizedDescription)"
            }
        }
    }
}

// ============================================================================
// TUEEHUB IPA STUDIO v8.0 — MODULE G: APP ICON COMPOSER, EXPORTED IPA INSPECTOR
// & RE-INSTALLER, INTERACTIVE DYLIB MANAGER & AI PROMPT LIBRARY
// ============================================================================

// MARK: - App Icon Composer Engine (Cắt vuông, thêm nhãn Clone/Badge & áp hàng loạt)
enum AppIconBadgePosition: String, CaseIterable, Identifiable, Sendable {
    case bottomRight = "Góc phải dưới"
    case bottomBanner = "Dải đáy"
    case topRight = "Góc phải trên"
    case none = "Không nhãn"

    var id: String { rawValue }
}

enum AppIconComposer {
    static func renderCompositeIcon(
        baseImage: UIImage,
        sizePx: CGFloat = 1024,
        badgeText: String,
        badgePosition: AppIconBadgePosition,
        badgeColor: UIColor,
        paddingRatio: CGFloat = 0,
        backgroundColor: UIColor = .black
    ) -> UIImage {
        let targetSize = CGSize(width: sizePx, height: sizePx)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)

        return renderer.image { ctx in
            let cg = ctx.cgContext
            backgroundColor.setFill()
            cg.fill(CGRect(origin: .zero, size: targetSize))

            let inset = sizePx * max(0, min(paddingRatio, 0.25))
            let drawArea = CGRect(
                x: inset,
                y: inset,
                width: sizePx - inset * 2,
                height: sizePx - inset * 2
            )

            // Aspect-fill center crop
            let srcW = max(1, baseImage.size.width * baseImage.scale)
            let srcH = max(1, baseImage.size.height * baseImage.scale)
            let scale = max(drawArea.width / srcW, drawArea.height / srcH)
            let scaledW = srcW * scale
            let scaledH = srcH * scale
            let imgRect = CGRect(
                x: drawArea.midX - scaledW / 2,
                y: drawArea.midY - scaledH / 2,
                width: scaledW,
                height: scaledH
            )

            cg.saveGState()
            cg.clip(to: drawArea)
            baseImage.draw(in: imgRect)
            cg.restoreGState()

            let cleanBadge = badgeText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanBadge.isEmpty, badgePosition != .none else { return }

            let fontSize: CGFloat = badgePosition == .bottomBanner ? (sizePx * 0.13) : (sizePx * 0.145)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: fontSize, weight: .heavy),
                .foregroundColor: UIColor.white
            ]
            let attrStr = NSAttributedString(string: cleanBadge, attributes: attrs)
            let textSize = attrStr.size()

            switch badgePosition {
            case .bottomBanner:
                let bannerH = max(textSize.height + sizePx * 0.07, sizePx * 0.22)
                let bannerRect = CGRect(x: 0, y: sizePx - bannerH, width: sizePx, height: bannerH)
                badgeColor.withAlphaComponent(0.92).setFill()
                cg.fill(bannerRect)
                let textOrigin = CGPoint(
                    x: (sizePx - textSize.width) / 2,
                    y: bannerRect.minY + (bannerH - textSize.height) / 2
                )
                attrStr.draw(at: textOrigin)

            case .bottomRight, .topRight:
                let pillPadX = sizePx * 0.06
                let pillPadY = sizePx * 0.03
                let pillW = min(sizePx * 0.84, textSize.width + pillPadX * 2)
                let pillH = textSize.height + pillPadY * 2
                let margin = sizePx * 0.06
                let pillX = sizePx - pillW - margin
                let pillY = badgePosition == .topRight ? margin : (sizePx - pillH - margin)
                let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
                let pillPath = UIBezierPath(roundedRect: pillRect, cornerRadius: pillH / 2)

                cg.saveGState()
                cg.setShadow(offset: CGSize(width: 0, height: sizePx * 0.01), blur: sizePx * 0.03, color: UIColor.black.withAlphaComponent(0.4).cgColor)
                badgeColor.setFill()
                pillPath.fill()
                cg.restoreGState()

                let textOrigin = CGPoint(
                    x: pillRect.minX + (pillW - textSize.width) / 2,
                    y: pillRect.minY + (pillH - textSize.height) / 2
                )
                attrStr.draw(at: textOrigin)

            case .none:
                break
            }
        }
    }
}

struct AppIconStudioView: View {
    let store: IPAWorkspaceStore
    @Environment(\.dismiss) private var dismiss

    @State private var baseImage: UIImage?
    @State private var badgeText = "CLONE"
    @State private var badgePosition: AppIconBadgePosition = .bottomBanner
    @State private var selectedColorIndex = 0
    @State private var paddingRatio: Double = 0
    @State private var isApplying = false

    private let palette: [(name: String, ui: UIColor, color: Color)] = [
        ("Xanh dương", .systemBlue, .blue),
        ("Đỏ", .systemRed, .red),
        ("Tím", .systemPurple, .purple),
        ("Xanh lá", .systemGreen, .green),
        ("Cam", .systemOrange, .orange),
        ("Đen", .black, .black)
    ]

    private var previewImage: UIImage? {
        guard let src = baseImage ?? store.appIconImage else { return nil }
        return AppIconComposer.renderCompositeIcon(
            baseImage: src,
            sizePx: 360,
            badgeText: badgeText,
            badgePosition: badgePosition,
            badgeColor: palette[selectedColorIndex].ui,
            paddingRatio: CGFloat(paddingRatio)
        )
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 12) {
                    if let img = previewImage {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 128, height: 128)
                            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 28, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.8)
                            }
                    } else {
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .fill(Color(uiColor: .tertiarySystemFill))
                            .frame(width: 128, height: 128)
                            .overlay {
                                Image(systemName: "app.dashed")
                                    .font(.largeTitle)
                                    .foregroundStyle(.secondary)
                            }
                    }

                    Button {
                        Haptics.light()
                        NativeFilePicker.shared.pick(types: [.image, .png, .jpeg]) { urls in
                            if let first = urls.first, let data = try? Data(contentsOf: first), let ui = UIImage(data: data) {
                                baseImage = ui
                                Haptics.light()
                            }
                        }
                    } label: {
                        Label("Chọn ảnh khác từ Tệp", systemImage: "photo")
                    }
                    .buttonStyle(StudioSecondaryButtonStyle(height: 36, cornerRadius: 10))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }

            Section("Tùy chỉnh nhãn App Icon (phân biệt bản Clone)") {
                Picker("Vị trí nhãn", selection: $badgePosition) {
                    ForEach(AppIconBadgePosition.allCases) { pos in
                        Text(pos.rawValue).tag(pos)
                    }
                }

                if badgePosition != .none {
                    TextField("Chữ trên nhãn (vd: CLONE, VIP, v2)", text: $badgeText)
                        .font(.subheadline.weight(.semibold))

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(Array(palette.enumerated()), id: \.offset) { idx, item in
                                Button {
                                    selectedColorIndex = idx
                                    Haptics.selection()
                                } label: {
                                    Circle()
                                        .fill(item.color)
                                        .frame(width: 28, height: 28)
                                        .overlay {
                                            if selectedColorIndex == idx {
                                                Image(systemName: "checkmark")
                                                    .font(.caption2.bold())
                                                    .foregroundStyle(.white)
                                            }
                                        }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(height: 36)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Viền đệm: \(Int(paddingRatio * 100))%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Slider(value: $paddingRatio, in: 0...0.2, step: 0.02)
                }
            }

            Section {
                Button {
                    applyRenderedIcon()
                } label: {
                    HStack(spacing: 7) {
                        if isApplying { ProgressView().tint(.white).controlSize(.small) }
                        Text(isApplying ? "Đang áp dụng Icon..." : "Áp dụng Icon vào IPA")
                    }
                }
                .buttonStyle(StudioPrimaryButtonStyle(tint: Color.blue, height: 42, cornerRadius: 12))
                .disabled(previewImage == nil || isApplying || store.summary == nil)
            }
        }
        .navigationTitle("Thiết kế App Icon")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func applyRenderedIcon() {
        guard let src = baseImage ?? store.appIconImage else { return }
        isApplying = true
        let rendered = AppIconComposer.renderCompositeIcon(
            baseImage: src,
            sizePx: 1024,
            badgeText: badgeText,
            badgePosition: badgePosition,
            badgeColor: palette[selectedColorIndex].ui,
            paddingRatio: CGFloat(paddingRatio)
        )
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("custom_icon_\(UUID().uuidString).png")
        if let png = rendered.pngData() {
            try? png.write(to: tempURL, options: .atomic)
            store.replaceAppIconsBatch(with: tempURL)
            isApplying = false
            dismiss()
        } else {
            isApplying = false
            store.showToast("Không xuất được ảnh PNG", isError: true)
        }
    }
}

// MARK: - Quick IPA Archive Metadata Inspector (No full extraction needed)
struct ExportedIPAMetadata: Sendable {
    let displayName: String
    let bundleID: String
    let version: String
    let minOS: String
    let entryCount: Int
    let hasEmbeddedProvision: Bool
    let sha256Short: String
}

enum QuickIPAInspector {
    static func inspect(ipaURL: URL) -> ExportedIPAMetadata? {
        guard let list = try? ZIPArchive.listEntries(zipURL: ipaURL, maxEntries: 4000) else { return nil }
        let infoEntryPath = list.first(where: {
            let comps = $0.path.split(separator: "/")
            return comps.count == 3 && comps[0] == "Payload" && comps[1].hasSuffix(".app") && comps[2] == "Info.plist"
        })?.path

        let hasProv = list.contains(where: {
            let comps = $0.path.split(separator: "/")
            return comps.count == 3 && comps[0] == "Payload" && comps[1].hasSuffix(".app") && comps[2] == "embedded.mobileprovision"
        })

        var name = ipaURL.deletingPathExtension().lastPathComponent
        var bid = "unknown"
        var ver = "1.0"
        var minOS = "N/A"

        if let infoPath = infoEntryPath,
           let extracted = try? ZIPArchive.readEntriesData(zipURL: ipaURL, matching: { $0 == infoPath }, maxTotalBytes: 2_000_000),
           let plistData = extracted[infoPath],
           let dict = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] {
            name = (dict["CFBundleDisplayName"] as? String) ?? (dict["CFBundleName"] as? String) ?? name
            bid = (dict["CFBundleIdentifier"] as? String) ?? bid
            ver = (dict["CFBundleShortVersionString"] as? String) ?? ver
            minOS = (dict["MinimumOSVersion"] as? String) ?? minOS
        }

        var sha = "N/A"
        if let handle = try? FileHandle(forReadingFrom: ipaURL) {
            defer { try? handle.close() }
            var hasher = SHA256()
            while true {
                let chunk = (try? handle.read(upToCount: 1_048_576)) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
            }
            sha = hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
        }

        return ExportedIPAMetadata(
            displayName: name,
            bundleID: bid,
            version: ver,
            minOS: minOS,
            entryCount: list.count,
            hasEmbeddedProvision: hasProv,
            sha256Short: sha
        )
    }
}

struct ExportedIPADetailSheet: View {
    let item: ExportedIPAItem
    let store: IPAWorkspaceStore
    @Environment(\.dismiss) private var dismiss

    @State private var meta: ExportedIPAMetadata?
    @State private var isLoading = true

    var body: some View {
        NavigationStack {
            List {
                if isLoading {
                    ProgressView("Đang đọc thông tin gói .ipa...")
                } else if let m = meta {
                    Section("Thông tin gói .IPA") {
                        LabeledContent("Tên hiển thị", value: m.displayName)
                        LabeledContent("Bundle ID", value: m.bundleID)
                        LabeledContent("Phiên bản", value: "v\(m.version)")
                        LabeledContent("Min iOS", value: m.minOS)
                        LabeledContent("Dung lượng", value: item.formattedSize)
                        LabeledContent("Số tệp bên trong", value: "\(m.entryCount)")
                        LabeledContent("Chứng chỉ nhúng", value: m.hasEmbeddedProvision ? "Có .mobileprovision" : "Chưa nhúng")
                        LabeledContent("SHA-256", value: m.sha256Short)
                    }

                    Section("Thao tác nhanh") {
                        Button {
                            dismiss()
                            store.reinstallExportedIPA(item, metadata: m)
                        } label: {
                            Label("Cài lại về iPhone", systemImage: "arrow.down.app.fill")
                        }
                        .buttonStyle(StudioPrimaryButtonStyle(tint: Color.blue, height: 42, cornerRadius: 12))

                        Button {
                            dismiss()
                            store.importIPA(from: item.url)
                        } label: {
                            Label("Mở lại vào Workspace để sửa tiếp", systemImage: "folder.badge.gearshape")
                        }

                        Button {
                            Haptics.light()
                            NativeShareHelper.share(url: item.url)
                        } label: {
                            Label("Chia sẻ tệp .IPA", systemImage: "square.and.arrow.up")
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "Không đọc được file .IPA",
                        systemImage: "exclamationmark.triangle",
                        description: Text("Tệp có thể đã bị xóa hoặc bị hỏng.")
                    )
                }
            }
            .navigationTitle(item.fileName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Đóng") { dismiss() }
                }
            }
            .task {
                let url = item.url
                let res = await Task.detached(priority: .userInitiated) {
                    QuickIPAInspector.inspect(ipaURL: url)
                }.value
                meta = res
                isLoading = false
            }
        }
    }
}

// MARK: - Interactive Mach-O Dylib Manager (Rewrite Path & Remove LC_LOAD_DYLIB with Undo)
struct InteractiveDylibListView: View {
    let store: IPAWorkspaceStore
    let machO: MachOInfo

    @State private var rewritingPath: String?
    @State private var newPathInput = ""

    private var currentMachO: MachOInfo {
        store.summary?.machO ?? machO
    }

    var body: some View {
        List {
            Section {
                if currentMachO.injectedDylibs.isEmpty {
                    Text("Không phát hiện dylib tùy chỉnh / tweak nào.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(currentMachO.injectedDylibs, id: \.self) { path in
                        Text(path)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .contextMenu {
                                Button {
                                    rewritingPath = path
                                    newPathInput = path
                                } label: {
                                    Label("Đổi đường dẫn LC_LOAD_DYLIB", systemImage: "pencil")
                                }
                                Button {
                                    UIPasteboard.general.string = path
                                    Haptics.light()
                                    store.showToast("Đã sao chép đường dẫn")
                                } label: {
                                    Label("Sao chép đường dẫn", systemImage: "doc.on.doc")
                                }
                                Button(role: .destructive) {
                                    store.removeDylibLoadCommandFromMainBinary(path: path)
                                } label: {
                                    Label("Gỡ lệnh load khỏi Mach-O", systemImage: "trash")
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    store.removeDylibLoadCommandFromMainBinary(path: path)
                                } label: {
                                    Label("Gỡ load", systemImage: "trash")
                                }
                                Button {
                                    rewritingPath = path
                                    newPathInput = path
                                } label: {
                                    Label("Đổi đường dẫn", systemImage: "pencil")
                                }
                                .tint(.orange)
                            }
                    }
                }
            } header: {
                Text("Dylib / Tweak nhúng trong gói (\(currentMachO.injectedDylibs.count))")
            } footer: {
                Text("Vuốt sang trái hoặc giữ lâu vào một dylib để đổi đường dẫn (vd: sang @rpath) hoặc gỡ bỏ lệnh load khỏi header Mach-O (có hỗ trợ Hoàn tác).")
            }

            if !currentMachO.rpaths.isEmpty {
                Section("LC_RPATH") {
                    ForEach(currentMachO.rpaths, id: \.self) { r in
                        Text(r).font(.caption.monospaced())
                    }
                }
            }

            Section("Toàn bộ thư viện liên kết (\(currentMachO.linkedDylibs.count))") {
                ForEach(currentMachO.linkedDylibs, id: \.self) { path in
                    Text(path)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .contextMenu {
                            Button {
                                rewritingPath = path
                                newPathInput = path
                            } label: {
                                Label("Đổi đường dẫn", systemImage: "pencil")
                            }
                            Button {
                                UIPasteboard.general.string = path
                                Haptics.light()
                                store.showToast("Đã copy")
                            } label: {
                                Label("Sao chép", systemImage: "doc.on.doc")
                            }
                        }
                }
            }
        }
        .navigationTitle("Mach-O Dylibs")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Đổi đường dẫn Dylib trong Mach-O", isPresented: Binding(
            get: { rewritingPath != nil },
            set: { if !$0 { rewritingPath = nil } }
        )) {
            TextField("@executable_path/Frameworks/...", text: $newPathInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Cập nhật") {
                if let old = rewritingPath {
                    store.rewriteDylibLoadPathInMainBinary(oldPath: old, newPath: newPathInput)
                }
                rewritingPath = nil
            }
            Button("Hủy", role: .cancel) { rewritingPath = nil }
        } message: {
            Text(rewritingPath ?? "")
        }
    }
}

// MARK: - AI Studio Prompt Library & Role Presets (Clean Sheet, Zero Clutter)
struct AIPromptTemplate: Identifiable, Sendable {
    let id: String
    let category: String
    let title: String
    let icon: String
    let prompt: String

    static let library: [AIPromptTemplate] = [
        AIPromptTemplate(
            id: "ipa_sideload_audit",
            category: "Mod & Sideload IPA",
            title: "Tối ưu toàn diện cho Free Apple ID",
            icon: "wand.and.stars",
            prompt: "Phân tích IPA đang mở và tạo đúng 1 khối ipa_patch tối ưu hoàn chỉnh để cài bằng chứng chỉ cá nhân / Free Apple ID: xóa PlugIns, Watch, _CodeSignature, bật UIFileSharingEnabled và gỡ giới hạn thiết bị."
        ),
        AIPromptTemplate(
            id: "ipa_clone_full",
            category: "Mod & Sideload IPA",
            title: "Nhân bản App + Đồng bộ PlugIns",
            icon: "doc.on.doc",
            prompt: "Tạo gói ipa_patch nhân bản ứng dụng hiện tại (.clone ở CFBundleIdentifier, thêm Clone vào tên hiển thị) và kèm bước sync_plugins_bundle_id để không xung đột extension."
        ),
        AIPromptTemplate(
            id: "ipa_jb_bypass_analysis",
            category: "Reverse Engineering",
            title: "Phân tích cơ chế chống Jailbreak",
            icon: "exclamationmark.shield",
            prompt: "Dựa trên thông tin Mach-O, dylib nhúng và các chuỗi URL/Entitlements của IPA hiện tại, chỉ ra khả năng app có kiểm tra Jailbreak hay không và gợi ý hướng phân tích/kiểm tra an toàn."
        ),
        AIPromptTemplate(
            id: "ipa_privacy_review",
            category: "Reverse Engineering",
            title: "Kiểm toán quyền riêng tư & SDK theo dõi",
            icon: "eye.trianglebadge.exclamationmark",
            prompt: "Liệt kê toàn bộ quyền nhạy cảm, SDK quảng cáo/theo dõi và các endpoint mạng đáng chú ý trong IPA này, đánh giá mức độ ảnh hưởng đến quyền riêng tư."
        ),
        AIPromptTemplate(
            id: "ipa_tweak_compat",
            category: "Reverse Engineering",
            title: "Kiểm tra tương thích Tweak .dylib",
            icon: "syringe",
            prompt: "Kiểm tra kiến trúc Mach-O, trạng thái FairPlay, LC_RPATH và các dylib đã nhúng trong IPA để cho biết khi tiêm thêm tweak .dylib cần lưu ý gì tránh crash."
        ),
        AIPromptTemplate(
            id: "swift_debug",
            category: "Lập trình & Tài liệu",
            title: "Tìm lỗi & tối ưu mã nguồn đính kèm",
            icon: "chevron.left.forwardslash.chevron.right",
            prompt: "Đọc kỹ mã nguồn hoặc tệp log lỗi tôi đính kèm, chỉ rõ nguyên nhân gốc rễ, vị trí dòng lỗi và đưa ra đoạn code đã sửa hoàn chỉnh."
        ),
        AIPromptTemplate(
            id: "doc_summarize",
            category: "Lập trình & Tài liệu",
            title: "Tóm tắt sâu tài liệu PDF / DOCX / XLSX",
            icon: "doc.text.magnifyingglass",
            prompt: "Tóm tắt cấu trúc chính, các con số quan trọng và danh sách hành động rút ra từ tài liệu tôi đính kèm, trình bày ngắn gọn bằng bảng hoặc gạch đầu dòng."
        )
    ]
}

struct AIPromptLibrarySheet: View {
    let hasOpenIPA: Bool
    let onSelectPrompt: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    private var categories: [String] {
        ["Mod & Sideload IPA", "Reverse Engineering", "Lập trình & Tài liệu"]
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(categories, id: \.self) { cat in
                    let items = AIPromptTemplate.library.filter { $0.category == cat }
                    Section(cat) {
                        ForEach(items) { item in
                            Button {
                                Haptics.light()
                                onSelectPrompt(item.prompt)
                                dismiss()
                            } label: {
                                HStack(alignment: .top, spacing: 12) {
                                    Image(systemName: item.icon)
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(.tint)
                                        .frame(width: 24)
                                        .padding(.top, 2)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.title)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        Text(item.prompt)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                            .disabled(!hasOpenIPA && cat != "Lập trình & Tài liệu")
                        }
                    }
                }
            }
            .navigationTitle("Thư viện lệnh AI")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Đóng") { dismiss() }
                }
            }
        }
    }
}
// === HOÀN TẤT TUEEHUB IPA STUDIO v8.0 FULL EDITION ===
