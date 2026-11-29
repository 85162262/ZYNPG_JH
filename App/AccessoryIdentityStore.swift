import CryptoKit
import Foundation
import Security

/// 管理本机 CarPlay 所需的 MFi 配件认证身份：
/// 默认自动载入并导入内置 `App/authentication`（`certificate.p7b + identity.pk8`）至 Keychain，
/// 同时支持通过系统「文件」选择器导入自定义证书文件或文件夹，以及一键恢复内置默认证书。
enum AccessoryIdentityStore {
    private static let service = "local.zynpg.jh.mfi-identity"
    private static let chainAccount = "certificate-chain"
    private static let leafAccount = "leaf-certificate"
    private static let keyTag = Data("local.zynpg.jh.mfi-identity.private-key".utf8)
    private static let customOriginDefaultsKey = "mfiIdentityCustomImported"
    private static let maximumIdentityFileSize = 65_536

    enum Source {
        case keychainDefault
        case keychainCustom
        case bundleImported
        case bundleInMemory
        case documents

        var shortLabel: String {
            switch self {
            case .keychainDefault, .bundleImported, .bundleInMemory:
                return "内置默认证书"
            case .keychainCustom:
                return "外部导入证书"
            case .documents:
                return "Documents 导入"
            }
        }

        var logMessage: String {
            switch self {
            case .keychainDefault:
                return "已从本机 Keychain 载入默认 MFi 证书，ECDSA 自检通过"
            case .keychainCustom:
                return "已从本机 Keychain 载入外部导入的 MFi 证书，ECDSA 自检通过"
            case .bundleImported:
                return "已将内置 authentication 默认证书导入本机 Keychain，ECDSA 自检通过"
            case .bundleInMemory:
                return "已载入内置 authentication 默认证书，ECDSA 自检通过"
            case .documents:
                return "已从 Documents 导入 MFi 证书到本机 Keychain，ECDSA 自检通过"
            }
        }
    }

    static var hasBundledDefault: Bool {
        guard bundledURL(name: "certificate", ext: "p7b") != nil else { return false }
        if bundledURL(name: "identity", ext: "pk8") != nil { return true }
        return bundledURL(name: "leaf", ext: "cer") != nil && bundledURL(name: "private", ext: "x963") != nil
    }

    static var isUsingCustomIdentity: Bool {
        UserDefaults.standard.bool(forKey: customOriginDefaultsKey)
    }

    /// 优先从 Keychain 快速载入已验证的身份；仅在 Keychain 为空时才导入内置 `App/authentication` 证书。
    static func loadAvailable() throws -> (identity: AccessoryIdentity, source: Source) {
        if let stored = try? load() {
            return (stored, isUsingCustomIdentity ? .keychainCustom : .keychainDefault)
        }
        if hasBundledDefault {
            let bundled = try importBundledDefault()
            return (bundled.identity, bundled.persisted ? .bundleImported : .bundleInMemory)
        }
        if let imported = try? importFromDocuments() {
            return (imported, .documents)
        }
        throw StoreError.identityMissing
    }

    static func load() throws -> AccessoryIdentity {
        let chain = try readData(account: chainAccount)
        let leaf = try readData(account: leafAccount)
        let key = try readPrivateKey()
        return try AccessoryIdentity(certificateChain: chain, leafCertificate: leaf, privateKey: key)
    }

    /// 载入内置 `App/authentication` 默认证书（`certificate.p7b + identity.pk8` 或三件套）并自动导入本机 Keychain。
    /// 若在未签名模拟器环境下 Keychain 返回权限错误（如 -34018），自动降级使用内存态证书。
    static func importBundledDefault() throws -> (identity: AccessoryIdentity, persisted: Bool) {
        clearPickerStaging()
        var components = try readBundledComponents()
        defer { components.x963.resetBytes(in: 0..<components.x963.count) }
        let verified = try AccessoryIdentity(
            certificateChain: components.chain,
            leafCertificate: components.leaf,
            privateKeyX963: components.x963
        )
        if let stored = try? persist(
            chain: components.chain,
            leaf: components.leaf,
            privateKeyX963: components.x963,
            isCustom: false
        ) {
            return (stored, true)
        }
        UserDefaults.standard.set(false, forKey: customOriginDefaultsKey)
        return (verified, false)
    }

    static func loadFromBundle() throws -> AccessoryIdentity {
        try importBundledDefault().identity
    }

    static func importFromDocuments() throws -> AccessoryIdentity {
        let directory = try stagingDirectory()
        guard FileManager.default.fileExists(atPath: directory.path) else {
            throw StoreError.identityMissing
        }
        let identity = try importDirectory(directory, isCustom: true)
        try? FileManager.default.removeItem(at: directory)
        return identity
    }

    /// 从系统「文件」选择器选中的文件夹或文件导入证书并存入 Keychain。
    /// 支持一次性多选 `certificate.p7b + identity.pk8`（或三件套），也支持逐个单选分步导入。
    static func importFromURLs(_ urls: [URL]) throws -> AccessoryIdentity {
        guard !urls.isEmpty else { throw StoreError.identityMissing }
        var accessTokens: [URL] = []
        for url in urls {
            if url.startAccessingSecurityScopedResource() {
                accessTokens.append(url)
            }
        }
        defer {
            for url in accessTokens {
                url.stopAccessingSecurityScopedResource()
            }
        }

        if urls.count == 1,
           let single = urls.first,
           (try? single.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            clearPickerStaging()
            return try importDirectory(single, isCustom: true)
        }

        var filesByName: [String: URL] = [:]
        for url in urls {
            filesByName[url.lastPathComponent.lowercased()] = url
        }

        if hasCompleteFileSet(filesByName) {
            clearPickerStaging()
            return try importFileMap(filesByName, isCustom: true)
        }

        // 若用户在单次文件选择中只点选了其中一个文件，先暂存到受保护目录，凑齐后立即完成导入：
        let staging = try pickerStagingDirectory()
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        for url in urls {
            let data = try readBounded(url)
            let destination = staging.appendingPathComponent(url.lastPathComponent.lowercased())
            try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }

        let stagedContents = (try? FileManager.default.contentsOfDirectory(
            at: staging,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        var stagedMap: [String: URL] = [:]
        for url in stagedContents {
            stagedMap[url.lastPathComponent.lowercased()] = url
        }

        if hasCompleteFileSet(stagedMap) {
            defer { clearPickerStaging() }
            return try importFileMap(stagedMap, isCustom: true)
        }

        let hasChain = stagedMap["certificate.p7b"] != nil || stagedMap.keys.contains(where: { $0.hasSuffix(".p7b") })
        let hasKey = stagedMap["identity.pk8"] != nil || stagedMap["private.x963"] != nil
            || stagedMap.keys.contains(where: { $0.hasSuffix(".pk8") || $0.hasSuffix(".x963") })
        if hasChain && !hasKey {
            throw StoreError.partialSelection("已暂存证书链 certificate.p7b，请继续选择对应的私钥文件（identity.pk8 或 private.x963），或在文件选择器右上角开启多选同时选中。")
        }
        if hasKey && !hasChain {
            throw StoreError.partialSelection("已暂存私钥文件，请继续选择对应的证书链文件（certificate.p7b）。")
        }
        throw StoreError.invalidStagingFile("certificate.p7b 与 identity.pk8 / private.x963")
    }

    static func deleteStoredIdentity() {
        clearPickerStaging()
        SecItemDelete(privateKeyQuery() as CFDictionary)
        for account in [chainAccount, leafAccount] {
            SecItemDelete(dataQuery(account: account) as CFDictionary)
        }
        UserDefaults.standard.removeObject(forKey: customOriginDefaultsKey)
    }

    // MARK: - Internal Helpers

    private static func bundledURL(name: String, ext: String) -> URL? {
        Bundle.main.url(forResource: name, withExtension: ext)
            ?? Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "authentication")
            ?? Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "BundledIdentity")
    }

    private static func readBundledComponents() throws -> (chain: Data, leaf: Data, x963: Data) {
        guard let chainURL = bundledURL(name: "certificate", ext: "p7b") else {
            throw StoreError.identityMissing
        }
        let chain = try readBounded(chainURL)
        if let leafURL = bundledURL(name: "leaf", ext: "cer"),
           let keyURL = bundledURL(name: "private", ext: "x963") {
            let leaf = try readBounded(leafURL)
            let x963 = try readBounded(keyURL)
            return (chain, leaf, x963)
        }
        if let pk8URL = bundledURL(name: "identity", ext: "pk8") {
            var pk8 = try readBounded(pk8URL)
            defer { pk8.resetBytes(in: 0..<pk8.count) }
            let x963 = try convertPKCS8ToX963(pk8)
            let leaf = try extractMatchingLeafCertificate(from: chain, matchingX963: x963)
            return (chain, leaf, x963)
        }
        throw StoreError.identityMissing
    }

    private static func hasCompleteFileSet(_ files: [String: URL]) -> Bool {
        let hasChain = files["certificate.p7b"] != nil || files.keys.contains(where: { $0.hasSuffix(".p7b") })
        let hasKey = files["private.x963"] != nil || files["identity.pk8"] != nil
            || files.keys.contains(where: { $0.hasSuffix(".x963") || $0.hasSuffix(".pk8") })
        return hasChain && hasKey
    }

    private static func importDirectory(_ directory: URL, isCustom: Bool) throws -> AccessoryIdentity {
        let contents = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        )
        var filesByName: [String: URL] = [:]
        for url in contents {
            filesByName[url.lastPathComponent.lowercased()] = url
        }
        return try importFileMap(filesByName, isCustom: isCustom)
    }

    private static func importFileMap(_ files: [String: URL], isCustom: Bool) throws -> AccessoryIdentity {
        guard let chainURL = files["certificate.p7b"] ?? files.first(where: { $0.key.hasSuffix(".p7b") })?.value else {
            throw StoreError.invalidStagingFile("certificate.p7b")
        }
        let chain = try readBounded(chainURL)

        var x963: Data
        if let x963URL = files["private.x963"] ?? files.first(where: { $0.key.hasSuffix(".x963") })?.value {
            x963 = try readBounded(x963URL)
        } else if let pk8URL = files["identity.pk8"] ?? files.first(where: { $0.key.hasSuffix(".pk8") })?.value {
            var pk8 = try readBounded(pk8URL)
            defer { pk8.resetBytes(in: 0..<pk8.count) }
            x963 = try convertPKCS8ToX963(pk8)
        } else {
            throw StoreError.invalidStagingFile("identity.pk8 或 private.x963")
        }
        defer { x963.resetBytes(in: 0..<x963.count) }

        let leaf: Data
        if let leafURL = files["leaf.cer"] ?? files.first(where: { $0.key.hasSuffix(".cer") || $0.key.hasSuffix(".der") })?.value {
            leaf = try readBounded(leafURL)
        } else {
            leaf = try extractMatchingLeafCertificate(from: chain, matchingX963: x963)
        }

        return try persist(chain: chain, leaf: leaf, privateKeyX963: x963, isCustom: isCustom)
    }

    private static func persist(chain: Data, leaf: Data, privateKeyX963: Data, isCustom: Bool) throws -> AccessoryIdentity {
        _ = try AccessoryIdentity(certificateChain: chain, leafCertificate: leaf, privateKeyX963: privateKeyX963)
        do {
            try replacePrivateKey(privateKeyX963)
            try replaceData(chain, account: chainAccount)
            try replaceData(leaf, account: leafAccount)
            UserDefaults.standard.set(isCustom, forKey: customOriginDefaultsKey)
            return try load()
        } catch {
            deleteStoredIdentity()
            throw error
        }
    }

    private static func convertPKCS8ToX963(_ pkcs8: Data) throws -> Data {
        if let key = try? P256.Signing.PrivateKey(derRepresentation: pkcs8) {
            return key.x963Representation
        }
        if let text = String(data: pkcs8, encoding: .utf8),
           let key = try? P256.Signing.PrivateKey(pemRepresentation: text) {
            return key.x963Representation
        }
        // 兼容省略了 [1] publicKey 的 67 字节精简 PKCS#8 / SEC1 ECPrivateKey（04 20 + 32 字节私钥标量 d）：
        let bytes = [UInt8](pkcs8)
        if bytes.count >= 34 {
            for offset in 0...(bytes.count - 34) {
                if bytes[offset] == 0x04 && bytes[offset + 1] == 0x20 {
                    let scalar = Data(bytes[(offset + 2)..<(offset + 34)])
                    if let key = try? P256.Signing.PrivateKey(rawRepresentation: scalar) {
                        return key.x963Representation
                    }
                }
            }
        }
        throw StoreError.invalidPrivateKey
    }

    /// 从 PKCS#7 DER (`certificate.p7b`) 中扫描并提取与 P-256 私钥公钥完全匹配的 X.509 叶子证书。
    private static func extractMatchingLeafCertificate(from p7b: Data, matchingX963 x963: Data) throws -> Data {
        guard x963.count == 97 else { throw StoreError.invalidPrivateKey }
        let expectedPublicKey = x963.prefix(65)
        let bytes = [UInt8](p7b)
        var index = 0
        while index + 4 < bytes.count {
            if bytes[index] == 0x30 {
                if let total = asn1TotalLength(bytes, at: index), total >= 128, index + total <= bytes.count {
                    let candidate = Data(bytes[index..<(index + total)])
                    if let cert = SecCertificateCreateWithData(nil, candidate as CFData),
                       let pubKey = SecCertificateCopyKey(cert),
                       let pubBytes = SecKeyCopyExternalRepresentation(pubKey, nil) as Data?,
                       pubBytes == expectedPublicKey {
                        return candidate
                    }
                }
            }
            index += 1
        }
        throw StoreError.leafExtractionFailed
    }

    private static func asn1TotalLength(_ bytes: [UInt8], at offset: Int) -> Int? {
        guard offset + 2 <= bytes.count else { return nil }
        let firstLen = Int(bytes[offset + 1])
        if firstLen < 0x80 {
            return 2 + firstLen
        }
        let countOfLenBytes = firstLen & 0x7f
        guard (1...3).contains(countOfLenBytes), offset + 2 + countOfLenBytes <= bytes.count else {
            return nil
        }
        var contentLength = 0
        for i in 0..<countOfLenBytes {
            contentLength = (contentLength << 8) | Int(bytes[offset + 2 + i])
        }
        return 2 + countOfLenBytes + contentLength
    }

    private static func stagingDirectory() throws -> URL {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw StoreError.documentsUnavailable
        }
        return documents.appendingPathComponent("IdentityImport", isDirectory: true)
    }

    private static func pickerStagingDirectory() throws -> URL {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw StoreError.documentsUnavailable
        }
        return appSupport.appendingPathComponent("IdentityPickerStaging", isDirectory: true)
    }

    private static func clearPickerStaging() {
        guard let staging = try? pickerStagingDirectory(),
              FileManager.default.fileExists(atPath: staging.path) else { return }
        if let files = try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) {
            for file in files {
                if let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize), size > 0, size <= maximumIdentityFileSize {
                    let zeros = Data(repeating: 0, count: size)
                    try? zeros.write(to: file, options: .atomic)
                }
                try? FileManager.default.removeItem(at: file)
            }
        }
        try? FileManager.default.removeItem(at: staging)
    }

    private static func readBounded(_ url: URL) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize,
              size > 0, size <= maximumIdentityFileSize else {
            throw StoreError.invalidStagingFile(url.lastPathComponent)
        }
        let data = try Data(contentsOf: url, options: [.uncached])
        guard !data.isEmpty, data.count <= maximumIdentityFileSize else {
            throw StoreError.invalidStagingFile(url.lastPathComponent)
        }
        return data
    }

    private static func replacePrivateKey(_ representation: Data) throws {
        var error: Unmanaged<CFError>?
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits: 256
        ]
        guard let key = SecKeyCreateWithData(representation as CFData, attributes as CFDictionary, &error) else {
            if let error { throw error.takeRetainedValue() }
            throw StoreError.invalidPrivateKey
        }
        SecItemDelete(privateKeyQuery() as CFDictionary)
        var query = privateKeyQuery()
        query[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        query[kSecValueRef] = key
        try requireSuccess(SecItemAdd(query as CFDictionary, nil))
    }

    private static func readPrivateKey() throws -> SecKey {
        var query = privateKeyQuery()
        query[kSecReturnRef] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        guard status != errSecItemNotFound else { throw StoreError.identityMissing }
        try requireSuccess(status)
        guard let key = value as! SecKey? else { throw StoreError.invalidPrivateKey }
        return key
    }

    private static func replaceData(_ data: Data, account: String) throws {
        let base = dataQuery(account: account)
        SecItemDelete(base as CFDictionary)
        var query = base
        query[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        query[kSecValueData] = data
        try requireSuccess(SecItemAdd(query as CFDictionary, nil))
    }

    private static func readData(account: String) throws -> Data {
        var query = dataQuery(account: account)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        guard status != errSecItemNotFound else { throw StoreError.identityMissing }
        try requireSuccess(status)
        guard let data = value as? Data else { throw StoreError.invalidStoredIdentity }
        return data
    }

    private static func privateKeyQuery() -> [CFString: Any] {
        [
            kSecClass: kSecClassKey,
            kSecAttrApplicationTag: keyTag,
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate
        ]
    }

    private static func dataQuery(account: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
    }

    private static func requireSuccess(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw StoreError.keychain(status) }
    }

    enum StoreError: LocalizedError {
        case documentsUnavailable
        case identityMissing
        case partialSelection(String)
        case invalidStagingFile(String)
        case invalidPrivateKey
        case leafExtractionFailed
        case invalidStoredIdentity
        case keychain(OSStatus)

        var errorDescription: String? {
            switch self {
            case .documentsUnavailable:
                return "App 的存储目录不可用"
            case .identityMissing:
                return "尚未找到可用的 MFi 配件认证证书"
            case .partialSelection(let hint):
                return hint
            case .invalidStagingFile(let name):
                return "缺少或无法读取证书文件：\(name)"
            case .invalidPrivateKey:
                return "导入的 P-256 私钥格式无效（支持 identity.pk8 或 private.x963）"
            case .leafExtractionFailed:
                return "无法从 certificate.p7b 提取与私钥匹配的叶子证书，请同时提供 leaf.cer"
            case .invalidStoredIdentity:
                return "Keychain 中存储的 MFi 身份已损坏"
            case .keychain(let status):
                return (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain 错误 (\(status))"
            }
        }
    }
}
