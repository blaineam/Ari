//
//  Storage.swift
//  Ari
//
//  Created by Blaine Miller on 2/8/25.
//


import Foundation

public class Storage {
    
    fileprivate init() { }
    
    enum Directory {
        // Only documents and other data that is user-generated, or that cannot otherwise be recreated by your application, should be stored in the <Application_Home>/Documents directory and will be automatically backed up by iCloud.
        case documents
        
        // Data that can be downloaded again or regenerated should be stored in the <Application_Home>/Library/Caches directory. Examples of files you should put in the Caches directory include database cache files and downloadable content, such as that used by magazine, newspaper, and map applications.
        case caches
        
        // Data that is synced to the users iCloud directory. Some capabilities must be setup for this to work
        case cloud
    }
    
    /// Returns URL constructed from specified directory
    static func getURL(for directory: Directory) -> URL {
        var targetUrl: URL?
        switch directory {
            case .documents:
                targetUrl = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            case .caches:
                targetUrl = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            case .cloud:
                // Use iCloudManager to get appropriate directory (iCloud if available, local otherwise)
                targetUrl = iCloudManager.shared.getDocumentsDirectory()
        }

        if let url = targetUrl {
            return url
        } else {
            fatalError("Could not create URL for specified directory!")
        }
    }
    
    
    /// Store an encodable struct to the specified directory on disk
    ///
    /// - Parameters:
    ///   - object: the encodable struct to store
    ///   - directory: where to store the struct
    ///   - fileName: what to name the file where the struct data will be stored
    static func store<T: Encodable>(_ object: T, to directory: Directory, as fileName: String) {
        let url = getURL(for: directory).appendingPathComponent(fileName, isDirectory: false)

        let encoder = JSONEncoder()
        do {
            let data = try encoder.encode(object)
            // Atomic write (temp file + rename) replaces any existing file in
            // one step, so concurrent store/retrieve on the same file never
            // observe a missing or partially-written file. The previous
            // exists-check + remove + create sequence raced between threads
            // and crashed in the fatalError below.
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])

        } catch {
            fatalError(error.localizedDescription)
        }
    }
    
    /// Retrieve and convert a struct from a file on disk
    ///
    /// - Parameters:
    ///   - fileName: name of the file where struct data is stored
    ///   - directory: directory where struct data is stored
    ///   - type: struct type (i.e. Message.self)
    /// - Returns: decoded struct model(s) of data
    static func retrieve<T: Decodable>(_ fileName: String, from directory: Directory, as type: T.Type) -> T? {
        let url = getURL(for: directory).appendingPathComponent(fileName, isDirectory: false)
        
        if !FileManager.default.fileExists(atPath: url.path) {
            return nil
            //fatalError("File at path \(url.path) does not exist!")
        }
        
        if let data = FileManager.default.contents(atPath: url.path) {
            let decoder = JSONDecoder()
            do {
                let model = try decoder.decode(type, from: data)
                return model
            } catch {
                return nil
                //fatalError(error.localizedDescription)
            }
        } else {
            return nil
            //fatalError("No data at \(url.path)!")
        }
    }
    
    /// Remove all files at specified directory
    static func clear(_ directory: Directory) {
        let url = getURL(for: directory)
        do {
            let contents = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [])
            for fileUrl in contents {
                try FileManager.default.removeItem(at: fileUrl)
            }
        } catch {
            fatalError(error.localizedDescription)
        }
    }
    
    /// Remove specified file from specified directory
    static func remove(_ fileName: String, from directory: Directory) {
        let url = getURL(for: directory).appendingPathComponent(fileName, isDirectory: false)
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                fatalError(error.localizedDescription)
            }
        }
    }
    
    /// Returns iCloud Documents URL for conversation file version checking
    /// Note: This now returns local documents if iCloud is not available
    static func getCloudURL() -> URL {
        return getURL(for: .cloud)
    }

    /// Returns the local documents directory (never iCloud)
    static func getLocalURL() -> URL {
        return iCloudManager.shared.getLocalDocumentsDirectory()
    }
    
    /// Returns BOOL indicating whether file exists at specified directory with specified file name
    static func fileExists(_ fileName: String, in directory: Directory) -> Bool {
        let url = getURL(for: directory).appendingPathComponent(fileName, isDirectory: false)
        return FileManager.default.fileExists(atPath: url.path)
    }
}


/// Runs blocking file/iCloud work off BOTH the main actor and the Swift
/// cooperative thread pool.
///
/// `Task.detached` is the obvious way to get off the main actor, and it is the
/// wrong tool here. Detached tasks run on the cooperative pool, which is sized
/// to roughly one thread per core and assumes work yields rather than blocks.
/// FileProvider/iCloud calls block for as long as the sync daemon takes, so a
/// couple of 3-second pollers can occupy the whole pool. The main thread stays
/// responsive — nothing shows up in a main-thread stall detector — while every
/// other async task (response streaming, speech callbacks) is starved behind
/// them. That reads to a user as "the app is fine but everything it does is
/// choppy", which is exactly the symptom this caused.
///
/// A dedicated concurrent DispatchQueue has no such contract: blocking a thread
/// there costs only that thread.
enum CloudIO {
    static let queue = DispatchQueue(label: "com.ari.cloud-io",
                                     qos: .utility,
                                     attributes: .concurrent)

    static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }
}
