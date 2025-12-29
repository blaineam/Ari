//
//  MockProtocols.swift
//  AriTests
//
//  Mock protocols and implementations for testing
//

import Foundation
import CryptoKit
@testable import Ari

// MARK: - File Manager Protocol

protocol FileManagerProtocol {
    func fileExists(atPath path: String) -> Bool
    func contents(atPath path: String) -> Data?
    func createFile(atPath path: String, contents data: Data?, attributes attr: [FileAttributeKey: Any]?) -> Bool
    func removeItem(at URL: URL) throws
    func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool, attributes: [FileAttributeKey: Any]?) throws
    func contentsOfDirectory(at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?, options mask: FileManager.DirectoryEnumerationOptions) throws -> [URL]
    func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL]
}

extension FileManager: FileManagerProtocol {}

// MARK: - Mock File Manager

class MockFileManager: FileManagerProtocol {
    var files: [String: Data] = [:]
    var directories: Set<String> = []
    var shouldFailOnWrite = false
    var shouldFailOnRead = false
    var removeItemCalled = false
    var createDirectoryCalled = false

    func fileExists(atPath path: String) -> Bool {
        return files[path] != nil
    }

    func contents(atPath path: String) -> Data? {
        if shouldFailOnRead { return nil }
        return files[path]
    }

    func createFile(atPath path: String, contents data: Data?, attributes attr: [FileAttributeKey: Any]?) -> Bool {
        if shouldFailOnWrite { return false }
        files[path] = data
        return true
    }

    func removeItem(at url: URL) throws {
        removeItemCalled = true
        files.removeValue(forKey: url.path)
    }

    func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool, attributes: [FileAttributeKey: Any]?) throws {
        createDirectoryCalled = true
        directories.insert(url.path)
    }

    func contentsOfDirectory(at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?, options mask: FileManager.DirectoryEnumerationOptions) throws -> [URL] {
        return files.keys.filter { $0.hasPrefix(url.path) }.map { URL(fileURLWithPath: $0) }
    }

    func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL] {
        return [URL(fileURLWithPath: "/mock/documents")]
    }
}

// MARK: - Mock UserDefaults

class MockUserDefaults: UserDefaults {
    private var storage: [String: Any] = [:]

    override func set(_ value: Any?, forKey defaultName: String) {
        storage[defaultName] = value
    }

    override func object(forKey defaultName: String) -> Any? {
        return storage[defaultName]
    }

    override func string(forKey defaultName: String) -> String? {
        return storage[defaultName] as? String
    }

    override func data(forKey defaultName: String) -> Data? {
        return storage[defaultName] as? Data
    }

    override func bool(forKey defaultName: String) -> Bool {
        return storage[defaultName] as? Bool ?? false
    }

    override func integer(forKey defaultName: String) -> Int {
        return storage[defaultName] as? Int ?? 0
    }

    override func removeObject(forKey defaultName: String) {
        storage.removeValue(forKey: defaultName)
    }

    func reset() {
        storage.removeAll()
    }
}

// MARK: - Mock Keychain

class MockKeychain {
    static var storage: [String: Data] = [:]

    static func save(key: String, data: Data) -> Bool {
        storage[key] = data
        return true
    }

    static func load(key: String) -> Data? {
        return storage[key]
    }

    static func delete(key: String) -> Bool {
        storage.removeValue(forKey: key)
        return true
    }

    static func reset() {
        storage.removeAll()
    }
}

// MARK: - URLSession Protocol for Mocking

protocol URLSessionProtocol {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: URLSessionProtocol {}

// MARK: - Mock URLSession

class MockURLSession: URLSessionProtocol, @unchecked Sendable {
    var mockData: Data?
    var mockResponse: URLResponse?
    var mockError: Error?
    var lastRequest: URLRequest?

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lastRequest = request
        if let error = mockError {
            throw error
        }
        guard let data = mockData, let response = mockResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, response)
    }
}

// MARK: - Test Data Factory

enum TestDataFactory {
    static func createMessage(
        content: String = "Test message",
        isCurrentUser: Bool = false,
        imageFilename: String? = nil,
        userImageFilenames: [String]? = nil
    ) -> Message {
        var message = Message(content: content, isCurrentUser: isCurrentUser)
        message.imageFilename = imageFilename
        message.userImageFilenames = userImageFilenames
        return message
    }

    static func createConversation(
        title: String = "Test Conversation",
        messages: [Message]? = nil,
        isPrivate: Bool = false,
        provider: ModelProvider = .local,
        model: String = "test-model"
    ) -> Conversation {
        var conversation = Conversation()
        conversation.title = title
        conversation.isPrivate = isPrivate
        conversation.selectedProvider = provider
        conversation.selectedModel = model
        if let messages = messages {
            conversation.messages = messages
        }
        return conversation
    }

    static func createChat(role: ChatRole = .user, content: String = "Test content") -> Chat {
        return Chat(role: role, content: content)
    }

    static func createEncryptedData(from string: String = "Test data") -> Data? {
        guard let data = string.data(using: .utf8) else { return nil }
        let key = SymmetricKey(size: .bits256)
        do {
            let sealedBox = try AES.GCM.seal(data, using: key)
            return sealedBox.combined
        } catch {
            return nil
        }
    }

    static func sampleAPIResponse() -> Data {
        let json = """
        {
            "choices": [
                {
                    "message": {
                        "content": "Test response from API"
                    }
                }
            ]
        }
        """
        return json.data(using: .utf8) ?? Data()
    }

    static func sampleErrorResponse(message: String = "Test error") -> Data {
        let json = """
        {
            "error": {
                "message": "\(message)",
                "type": "invalid_request_error",
                "code": "test_error"
            }
        }
        """
        return json.data(using: .utf8) ?? Data()
    }
}

// MARK: - Chat Role (for tests)

enum ChatRole: String, Codable {
    case user
    case assistant
    case system
}

// MARK: - Chat struct (for tests, matching app's Chat type)

struct Chat: Codable, Equatable {
    var role: ChatRole
    var content: String
}
