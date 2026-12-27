import Darwin
public import Foundation
public import RoostDomain
public import RoostIdentity
import Synchronization

/// Synchronous dispatch receipts use a mutex because transport dispatch callbacks cannot await.
/// Prepared intent is durable before dispatch; it remains conservative if its later update fails.
public nonisolated final class ListBannerJournal: Sendable {
  private struct Record: Codable {
    let version: Int
    let account: AccountID
    let receipt: ListBannerReceipt
  }
  private static let maximumBytes = 8192
  private static let temporaryDirectoryName = "ListBannerFiles"
  private struct State { var files: AccountReceiptStorage }
  private let root: URL
  private let fence: DurableAccountReceipts?
  private let state: Mutex<State>
  public init(root: ApplicationSupportRoot, fence: DurableAccountReceipts? = nil) {
    self.root = root.url
    self.fence = fence
    state = Mutex(
      State(
        files: AccountReceiptStorage(root: root, name: "ListBanners", folders: true, fence: fence)))
  }
  public func synchronize(_ owners: Set<AccountRef>) throws {
    try state.withLock { try $0.files.synchronize(owners) }
  }
  public func removeAccount(_ account: AccountID) throws {
    try state.withLock {
      $0.files.revokeOwner(account)
      try Self.removeTemporaryFiles(for: account, under: root)
      try $0.files.removeAccount(account)
    }
  }
  public func receipt(listID: String, owner: AccountRef) throws -> ListBannerReceipt? {
    try state.withLock { try Self.read(listID, owner: owner, files: $0.files) }
  }
  public func claim(_ receipt: ListBannerReceipt, owner: AccountRef) throws {
    try state.withLock { state in
      guard receipt.valid, try Self.read(receipt.listID, owner: owner, files: state.files) == nil
      else { throw ListBannerError.pending }
      try Self.write(receipt, owner: owner, files: state.files)
    }
  }
  public func update(_ receipt: ListBannerReceipt, owner: AccountRef) throws {
    try state.withLock { state in
      guard receipt.valid,
        let old = try Self.read(receipt.listID, owner: owner, files: state.files),
        old.operation == receipt.operation, old.action == receipt.action,
        !old.uploadDispatched || receipt.uploadDispatched,
        old.mediaID == nil || old.mediaID == receipt.mediaID,
        !old.writePrepared || receipt.writePrepared,
        !old.writeDispatched || receipt.writeDispatched,
        old.writeFence == nil || old.writeFence == receipt.writeFence,
        old.recoveryFence == nil || old.recoveryFence == receipt.recoveryFence
      else { throw ListBannerError.corrupt }
      try Self.write(receipt, owner: owner, files: state.files)
    }
  }
  public func temporaryURL(
    _ temporary: ListBannerReceipt.Temporary, receipt: ListBannerReceipt, owner: AccountRef
  ) throws -> URL {
    try state.withLock { state in
      guard let current = try Self.read(receipt.listID, owner: owner, files: state.files),
        current.operation == receipt.operation, current.temporaryFiles.contains(temporary)
      else { throw ListBannerError.corrupt }
      return try location(temporary, receipt: receipt, owner: owner)
    }
  }
  /// Records `temporary` on the receipt and creates/writes its `.multipart` file inside
  /// `ListBannerFiles/<digest>/<operation>/` while holding the journal lock and the
  /// `DurableAccountReceipts` session write barrier so account removal drains active writes and
  /// rejects late writes without orphaning `.multipart` files.
  public func stageTemporary(
    _ data: Data, temporary: ListBannerReceipt.Temporary, receipt: ListBannerReceipt,
    owner: AccountRef
  ) throws -> (receipt: ListBannerReceipt, url: URL) {
    let perform: () throws -> (receipt: ListBannerReceipt, url: URL) = {
      try self.state.withLock { state in
        guard var current = try Self.read(receipt.listID, owner: owner, files: state.files),
          current.operation == receipt.operation
        else { throw ListBannerError.corrupt }
        current.temporaryFiles.append(temporary)
        guard current.valid else { throw ListBannerError.corrupt }
        let filesRoot = self.root.appendingPathComponent(
          Self.temporaryDirectoryName, isDirectory: true)
        let accountDir = filesRoot.appendingPathComponent(
          try AccountDigest.of(owner.id), isDirectory: true)
        let operationDir = accountDir.appendingPathComponent(
          current.operation.uuidString, isDirectory: true)
        let file = operationDir.appendingPathComponent(temporary.name.uuidString + ".multipart")
        if try Self.directoryExistsStrictly(filesRoot),
          try Self.directoryExistsStrictly(accountDir),
          try Self.directoryExistsStrictly(operationDir)
        {
          try Self.requireAbsent(file)
        }
        try Self.write(current, owner: owner, files: state.files, fenced: false)
        try Self.ensureProtectedDirectory(filesRoot)
        try Self.ensureProtectedDirectory(accountDir)
        try Self.ensureProtectedDirectory(operationDir)
        try Self.requireAbsent(file)
        try data.write(to: file, options: [.withoutOverwriting, .completeFileProtection])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return (receipt: current, url: file)
      }
    }
    if let fence {
      return try fence.withWrite(owner: owner, perform)
    }
    return try perform()
  }
  /// The only removable paths are generated UUID files in this receipt's private directory.
  /// Those names are the verification: a regular file there is unlinked without reading it, so
  /// a truncated upload body cannot block cleanup. One journal write records the result.
  public func cleanupTemporary(_ receipt: ListBannerReceipt, owner: AccountRef) throws
    -> ListBannerReceipt
  {
    let perform: () throws -> ListBannerReceipt = {
      try self.state.withLock { state in
        guard var current = try Self.read(receipt.listID, owner: owner, files: state.files),
          current.operation == receipt.operation
        else { throw ListBannerError.corrupt }
        guard !current.temporaryFiles.isEmpty else { return current }
        let filesRoot = self.root.appendingPathComponent(
          Self.temporaryDirectoryName, isDirectory: true)
        let accountDir = filesRoot.appendingPathComponent(
          try AccountDigest.of(owner.id), isDirectory: true)
        let operationDir = accountDir.appendingPathComponent(
          current.operation.uuidString, isDirectory: true)
        if try Self.directoryExistsStrictly(filesRoot),
          try Self.directoryExistsStrictly(accountDir),
          try Self.directoryExistsStrictly(operationDir)
        {
          for temporary in current.temporaryFiles {
            let url = operationDir.appendingPathComponent(temporary.name.uuidString + ".multipart")
            var st = stat()
            if unsafe lstat(url.path, &st) != 0 {
              if errno == ENOENT { continue }
              throw ListBannerError.corrupt
            }
            guard (st.st_mode & S_IFMT) == S_IFREG else {
              throw ListBannerError.corrupt
            }
            try FileManager.default.removeItem(at: url)
          }
          _ = unsafe Darwin.rmdir(operationDir.path)
        }
        current.temporaryFiles = []
        try Self.write(current, owner: owner, files: state.files, fenced: false)
        return current
      }
    }
    if let fence {
      return try fence.withWrite(owner: owner, perform)
    }
    return try perform()
  }
  /// Authoritatively deletes `ListBannerFiles/<digest>` for `account` under `rootURL` without
  /// following symlinks. Fails closed with `ListBannerError.corrupt` if any directory or entry in
  /// the account's temporary subtree is a symlink or unexpected file type.
  static func removeTemporaryFiles(for account: AccountID, under rootURL: URL) throws {
    let filesRoot = rootURL.appendingPathComponent(Self.temporaryDirectoryName, isDirectory: true)
    guard try directoryExistsStrictly(filesRoot) else { return }
    let accountDir = filesRoot.appendingPathComponent(
      try AccountDigest.of(account), isDirectory: true)
    guard try directoryExistsStrictly(accountDir) else { return }
    let manager = FileManager.default
    let opDirs = try manager.contentsOfDirectory(at: accountDir, includingPropertiesForKeys: nil)
    var validatedFiles: [URL] = []
    var validatedOps: [URL] = []
    // Validate the complete inventory before unlinking anything. No symlink is ever followed.
    for opDir in opDirs {
      try validateDirectory(opDir)
      guard UUID(uuidString: opDir.lastPathComponent) != nil else {
        throw ListBannerError.corrupt
      }
      validatedOps.append(opDir)
      let children = try manager.contentsOfDirectory(at: opDir, includingPropertiesForKeys: nil)
      for file in children {
        var st = stat()
        guard unsafe lstat(file.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
          file.pathExtension == "multipart",
          UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil
        else { throw ListBannerError.corrupt }
        validatedFiles.append(file)
      }
    }
    for file in validatedFiles {
      do {
        try manager.removeItem(at: file)
      } catch CocoaError.fileNoSuchFile {}
    }
    for opDir in validatedOps {
      do {
        try manager.removeItem(at: opDir)
      } catch CocoaError.fileNoSuchFile {}
    }
    do {
      try manager.removeItem(at: accountDir)
    } catch CocoaError.fileNoSuchFile {}
  }
  private static func directoryExistsStrictly(_ url: URL) throws -> Bool {
    var st = stat()
    if unsafe lstat(url.path, &st) != 0 {
      if errno == ENOENT { return false }
      throw ListBannerError.corrupt
    }
    guard (st.st_mode & S_IFMT) == S_IFDIR else { throw ListBannerError.corrupt }
    return true
  }
  private static func validateDirectory(_ url: URL) throws {
    var st = stat()
    guard unsafe lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
      throw ListBannerError.corrupt
    }
  }
  private static func requireAbsent(_ url: URL) throws {
    var st = stat()
    if unsafe lstat(url.path, &st) == 0 {
      throw ListBannerError.corrupt
    }
    guard errno == ENOENT else { throw ListBannerError.corrupt }
  }
  private static func ensureProtectedDirectory(_ url: URL) throws {
    if try directoryExistsStrictly(url) { return }
    #if os(iOS)
      let attributes: [FileAttributeKey: Any] = [
        .posixPermissions: 0o700,
        .protectionKey: FileProtectionType.complete,
      ]
    #else
      let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
    #endif
    try FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: false, attributes: attributes)
    try validateDirectory(url)
  }
  private func location(
    _ temporary: ListBannerReceipt.Temporary, receipt: ListBannerReceipt, owner: AccountRef
  ) throws -> URL {
    root.appendingPathComponent(Self.temporaryDirectoryName, isDirectory: true)
      .appendingPathComponent(try AccountDigest.of(owner.id), isDirectory: true)
      .appendingPathComponent(receipt.operation.uuidString, isDirectory: true)
      .appendingPathComponent(temporary.name.uuidString + ".multipart")
  }
  public func finish(_ receipt: ListBannerReceipt, owner: AccountRef) throws {
    try state.withLock { state in
      guard let current = try Self.read(receipt.listID, owner: owner, files: state.files),
        current.operation == receipt.operation, current.temporaryFiles.isEmpty
      else { throw ListBannerError.corrupt }
      try FileManager.default.removeItem(at: state.files.file(owner, item: receipt.listID))
    }
  }
  private static func read(_ listID: String, owner: AccountRef, files: AccountReceiptStorage) throws
    -> ListBannerReceipt?
  {
    guard !listID.isEmpty, listID.utf8.count <= 1024 else { throw ListBannerError.corrupt }
    guard
      let record: Record = try files.read(
        files.file(owner, item: listID), maximumBytes: maximumBytes,
        corrupt: ListBannerError.corrupt)
    else { return nil }
    guard record.version == 1, record.account == owner.id, record.receipt.listID == listID,
      record.receipt.valid
    else { throw ListBannerError.corrupt }
    return record.receipt
  }
  private static func write(
    _ receipt: ListBannerReceipt, owner: AccountRef, files: AccountReceiptStorage,
    fenced: Bool = true
  ) throws {
    try files.write(
      Record(version: 1, account: owner.id, receipt: receipt),
      to: files.file(owner, item: receipt.listID), owner: owner, maximumBytes: maximumBytes,
      tooLarge: ListBannerError.corrupt, fenced: fenced)
  }
}
