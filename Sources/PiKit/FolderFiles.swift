import Foundation

/// The agent's folder as its file bridge sees it. Paths are relative
/// to the folder, use "/" separators, and never contain empty, "." or ".."
/// segments; a path whose target (through any symbolic link) leaves the
/// folder is refused.
struct FolderFiles {
  let root: URL
  private let canonicalRoot: String

  init(root: URL) {
    self.root = root.standardizedFileURL
    canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
  }

  struct Failure: Error {
    let code: String
    let message: String
  }

  func url(_ path: String) throws -> URL {
    if path.isEmpty {
      return root
    }

    let segments = path.split(separator: "/", omittingEmptySubsequences: false)

    guard !path.hasPrefix("/"), !segments.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
      throw Failure(code: "invalid", message: "\(path) is not a relative path")
    }

    let url = root.appendingPathComponent(path)

    // The deepest existing ancestor decides where the path really leads.
    var existing = url

    while !FileManager.default.fileExists(atPath: existing.path), existing.path != root.path {
      existing.deleteLastPathComponent()
    }

    let canonical = existing.resolvingSymlinksInPath().standardizedFileURL.path

    guard canonical == canonicalRoot || canonical.hasPrefix(canonicalRoot + "/") else {
      throw Failure(code: "permission_denied", message: "\(path) is outside the folder")
    }

    return url
  }

  func info(_ path: String) throws -> [String: Any] {
    try info(at: url(path))
  }

  private func info(at url: URL) throws -> [String: Any] {
    let attributes: [FileAttributeKey: Any]

    do {
      attributes = try FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
    } catch {
      throw Self.failure(error, path: url.path)
    }

    let directory = (attributes[.type] as? FileAttributeType) == .typeDirectory
    let modified = (attributes[.modificationDate] as? Date) ?? Date(timeIntervalSince1970: 0)

    return [
      "kind": directory ? "directory" : "file",
      "size": directory ? 0 : ((attributes[.size] as? NSNumber)?.intValue ?? 0),
      "mtimeMs": modified.timeIntervalSince1970 * 1000,
    ]
  }

  func list(_ path: String) throws -> [[String: Any]] {
    let directory = try url(path)
    try requireDirectory(directory, path: path)
    let names: [String]

    do {
      names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    } catch {
      throw Self.failure(error, path: path)
    }

    return names.sorted().compactMap { name in
      guard var entry = try? info(at: directory.appendingPathComponent(name)) else {
        return nil
      }

      entry["name"] = name

      return entry
    }
  }

  func read(_ path: String) throws -> Data {
    let file = try url(path)
    var isDirectory: ObjCBool = false

    guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory) else {
      throw Failure(code: "not_found", message: "\(path) does not exist")
    }

    guard !isDirectory.boolValue else {
      throw Failure(code: "is_directory", message: "\(path) is a directory")
    }

    do {
      return try Data(contentsOf: file)
    } catch {
      throw Self.failure(error, path: path)
    }
  }

  func readText(_ path: String) throws -> String {
    let data = try read(path)

    guard let text = String(data: data, encoding: .utf8) else {
      throw Failure(code: "invalid", message: "\(path) is not UTF-8 text")
    }

    return text
  }

  func write(_ path: String, _ data: Data) throws {
    guard !path.isEmpty else {
      throw Failure(code: "is_directory", message: "The folder itself is a directory")
    }

    let file = try url(path)

    do {
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      try data.write(to: file, options: .atomic)
    } catch {
      throw Self.failure(error, path: path)
    }
  }

  func createDirectory(_ path: String, recursive: Bool) throws {
    let directory = try url(path)

    if !recursive {
      try requireDirectory(directory.deletingLastPathComponent(), path: path)

      if FileManager.default.fileExists(atPath: directory.path) {
        throw Failure(code: "invalid", message: "\(path) already exists")
      }
    }

    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: recursive)
    } catch {
      throw Self.failure(error, path: path)
    }
  }

  func remove(_ path: String, recursive: Bool) throws {
    guard !path.isEmpty else {
      throw Failure(code: "permission_denied", message: "The folder itself cannot be removed")
    }

    let item = try url(path)
    var isDirectory: ObjCBool = false

    guard FileManager.default.fileExists(atPath: item.path, isDirectory: &isDirectory) else {
      throw Failure(code: "not_found", message: "\(path) does not exist")
    }

    if isDirectory.boolValue, !recursive,
       !((try? FileManager.default.contentsOfDirectory(atPath: item.path))?.isEmpty ?? true)
    {
      throw Failure(code: "invalid", message: "\(path) is not empty")
    }

    do {
      try FileManager.default.removeItem(at: item)
    } catch {
      throw Self.failure(error, path: path)
    }
  }

  func rename(_ from: String, _ to: String) throws {
    let source = try url(from)
    let destination = try url(to)

    guard FileManager.default.fileExists(atPath: source.path) else {
      throw Failure(code: "not_found", message: "\(from) does not exist")
    }

    do {
      try FileManager.default.createDirectory(
        at: destination.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      // Like rename(2), an existing file at the destination is replaced.
      if FileManager.default.fileExists(atPath: destination.path) {
        _ = try FileManager.default.replaceItemAt(destination, withItemAt: source)
      } else {
        try FileManager.default.moveItem(at: source, to: destination)
      }
    } catch {
      throw Self.failure(error, path: from)
    }
  }

  private func requireDirectory(_ url: URL, path: String) throws {
    var isDirectory: ObjCBool = false

    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
      throw Failure(code: "not_found", message: "\(path) does not exist")
    }

    guard isDirectory.boolValue else {
      throw Failure(code: "not_directory", message: "\(path) is not a directory")
    }
  }

  static func failure(_ error: Error, path: String) -> Failure {
    if let failure = error as? Failure {
      return failure
    }

    let nsError = error as NSError
    let posix = (nsError.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap {
      $0.domain == NSPOSIXErrorDomain ? Int32($0.code) : nil
    }

    switch (nsError.domain, nsError.code, posix) {
    case (_, _, ENOENT?), (NSCocoaErrorDomain, NSFileNoSuchFileError, _),
         (NSCocoaErrorDomain, NSFileReadNoSuchFileError, _):
      return Failure(code: "not_found", message: "\(path) does not exist")
    case (_, _, EACCES?), (_, _, EPERM?), (NSCocoaErrorDomain, NSFileWriteNoPermissionError, _),
         (NSCocoaErrorDomain, NSFileReadNoPermissionError, _):
      return Failure(code: "permission_denied", message: "\(path) is not accessible")
    case (_, _, ENOTDIR?):
      return Failure(code: "not_directory", message: "\(path) is not a directory")
    case (_, _, EISDIR?):
      return Failure(code: "is_directory", message: "\(path) is a directory")
    default:
      return Failure(code: "unknown", message: nsError.localizedDescription)
    }
  }
}
