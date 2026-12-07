// Apache-2.0 — Data models for MacOver-Lumine Ed25519 signing and bundle verification (ML-ADR-0004).

import Foundation

public struct PrivateKeyFile: Codable, Sendable, Equatable {
    public let keyId: String
    public let algorithm: String
    public let privateKeyBase64: String

    public init(keyId: String, algorithm: String = "ed25519", privateKeyBase64: String) {
        self.keyId = keyId
        self.algorithm = algorithm
        self.privateKeyBase64 = privateKeyBase64
    }
}

public struct PublicKeyEntry: Codable, Sendable, Equatable {
    public let keyId: String
    public let algorithm: String?
    public let role: String?
    public let publicKeyBase64: String
    public let notAfter: String?

    public init(
        keyId: String,
        algorithm: String? = "Ed25519",
        role: String? = nil,
        publicKeyBase64: String,
        notAfter: String? = nil
    ) {
        self.keyId = keyId
        self.algorithm = algorithm
        self.role = role
        self.publicKeyBase64 = publicKeyBase64
        self.notAfter = notAfter
    }

    private enum CodingKeys: String, CodingKey {
        case keyId
        case algorithm
        case role
        case publicKeyBase64
        case publicKey
        case notAfter
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.keyId = try container.decode(String.self, forKey: .keyId)
        self.algorithm = try container.decodeIfPresent(String.self, forKey: .algorithm)
        self.role = try container.decodeIfPresent(String.self, forKey: .role)
        self.notAfter = try container.decodeIfPresent(String.self, forKey: .notAfter)
        if let keyB64 = try container.decodeIfPresent(String.self, forKey: .publicKeyBase64) {
            self.publicKeyBase64 = keyB64
        } else if let keyB64 = try container.decodeIfPresent(String.self, forKey: .publicKey) {
            self.publicKeyBase64 = keyB64
        } else {
            throw DecodingError.keyNotFound(
                CodingKeys.publicKeyBase64,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Expected 'publicKeyBase64' or 'publicKey' field."
                )
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(keyId, forKey: .keyId)
        try container.encodeIfPresent(algorithm, forKey: .algorithm)
        try container.encodeIfPresent(role, forKey: .role)
        try container.encode(publicKeyBase64, forKey: .publicKeyBase64)
        try container.encodeIfPresent(notAfter, forKey: .notAfter)
    }
}

public struct SignatureEnvelope: Codable, Sendable, Equatable {
    public let algorithm: String
    public let keyId: String
    public let signature: String

    public init(algorithm: String = "ed25519", keyId: String, signature: String) {
        self.algorithm = algorithm
        self.keyId = keyId
        self.signature = signature
    }
}

public struct ManifestExecutable: Codable, Sendable, Equatable {
    public let path: String
    public let cdhash: String

    public init(path: String, cdhash: String) {
        self.path = path
        self.cdhash = cdhash
    }
}

public struct ManifestFile: Codable, Sendable, Equatable {
    public let path: String
    public let sha256: String
    public let size: UInt64
    public let mode: String

    public init(path: String, sha256: String, size: UInt64, mode: String) {
        self.path = path
        self.sha256 = sha256
        self.size = size
        self.mode = mode
    }
}

public struct RuntimeManifest: Codable, Sendable, Equatable {
    public let schemaVersion: String?
    public let id: String
    public let version: String
    public let protocolVersion: String
    public let minHostVersion: String
    public let arch: String
    public let keyId: String
    public let metallibSha256: String?
    public let createdAt: String?
    public let executables: [ManifestExecutable]
    public let files: [ManifestFile]

    public init(
        schemaVersion: String? = "1.0",
        id: String,
        version: String,
        protocolVersion: String,
        minHostVersion: String,
        arch: String,
        keyId: String,
        metallibSha256: String? = nil,
        createdAt: String? = nil,
        executables: [ManifestExecutable],
        files: [ManifestFile]
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.version = version
        self.protocolVersion = protocolVersion
        self.minHostVersion = minHostVersion
        self.arch = arch
        self.keyId = keyId
        self.metallibSha256 = metallibSha256
        self.createdAt = createdAt
        self.executables = executables
        self.files = files
    }
}

public struct IndexRevocation: Codable, Sendable, Equatable {
    public let versions: [String]
    public let cdhashes: [String]
    public let keyIds: [String]

    public init(versions: [String] = [], cdhashes: [String] = [], keyIds: [String] = []) {
        self.versions = versions
        self.cdhashes = cdhashes
        self.keyIds = keyIds
    }

    private enum CodingKeys: String, CodingKey {
        case versions
        case cdhashes
        case keyIds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.versions = try container.decodeIfPresent([String].self, forKey: .versions) ?? []
        self.cdhashes = try container.decodeIfPresent([String].self, forKey: .cdhashes) ?? []
        self.keyIds = try container.decodeIfPresent([String].self, forKey: .keyIds) ?? []
    }
}

public struct IndexVersionEntry: Codable, Sendable, Equatable {
    public let version: String
    public let protocolVersion: String?
    public let minHostVersion: String?
    public let arch: String?
    public let archiveUrl: String?
    public let archiveSha256: String?
    public let archiveSize: UInt64?
    public let manifestUrl: String?
    public let manifestSigUrl: String?
    public let manifestSha256: String?
    public let cdhashes: [String]?
    public let publishedAt: String?
    public let channel: String?

    public init(
        version: String,
        protocolVersion: String? = nil,
        minHostVersion: String? = nil,
        arch: String? = nil,
        archiveUrl: String? = nil,
        archiveSha256: String? = nil,
        archiveSize: UInt64? = nil,
        manifestUrl: String? = nil,
        manifestSigUrl: String? = nil,
        manifestSha256: String? = nil,
        cdhashes: [String]? = nil,
        publishedAt: String? = nil,
        channel: String? = nil
    ) {
        self.version = version
        self.protocolVersion = protocolVersion
        self.minHostVersion = minHostVersion
        self.arch = arch
        self.archiveUrl = archiveUrl
        self.archiveSha256 = archiveSha256
        self.archiveSize = archiveSize
        self.manifestUrl = manifestUrl
        self.manifestSigUrl = manifestSigUrl
        self.manifestSha256 = manifestSha256
        self.cdhashes = cdhashes
        self.publishedAt = publishedAt
        self.channel = channel
    }
}

public struct RuntimeIndex: Codable, Sendable, Equatable {
    public let schemaVersion: String?
    public let id: String?
    public let keyId: String?
    public let generatedAt: String?
    public let notAfter: String
    public let latest: String?
    public let versions: [IndexVersionEntry]
    public let revoked: IndexRevocation
    public let publicKeys: [PublicKeyEntry]?

    public init(
        schemaVersion: String? = "1.0",
        id: String? = nil,
        keyId: String? = nil,
        generatedAt: String? = nil,
        notAfter: String,
        latest: String? = nil,
        versions: [IndexVersionEntry],
        revoked: IndexRevocation = IndexRevocation(),
        publicKeys: [PublicKeyEntry]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.keyId = keyId
        self.generatedAt = generatedAt
        self.notAfter = notAfter
        self.latest = latest
        self.versions = versions
        self.revoked = revoked
        self.publicKeys = publicKeys
    }
}

public struct KeygenResult: Codable, Sendable, Equatable {
    public let keyId: String
    public let privateKeyPath: String
    public let publicKeyPath: String
    public let publicKeysPath: String
    public let publicKeyBase64: String
}

public struct VerifiedSignature: Codable, Sendable, Equatable {
    public let valid: Bool
    public let keyId: String
    public let role: String?
}

public struct BundleVerificationResult: Codable, Sendable, Equatable {
    public let valid: Bool
    public let id: String
    public let version: String
    public let indexKeyId: String
    public let manifestKeyId: String
    public let verifiedFiles: Int
    public let verifiedExecutables: [ManifestExecutable]
}
