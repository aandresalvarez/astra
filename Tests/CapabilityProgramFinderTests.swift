import Foundation
import Testing
@testable import ASTRA

@Suite("Looking for a program of a capability")
struct CapabilityProgramFinderTests {
    /// Two folders for programs, which are gone afterwards.
    private func withFolders(_ body: (_ first: URL, _ second: URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-finder-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folders = ["first", "second"].map { root.appendingPathComponent($0) }
        for folder in folders { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try await body(folders[0], folders[1])
    }

    private func write(_ name: String, in folder: URL, runs: Bool = true) throws -> String {
        let file = folder.appendingPathComponent(name)
        try Data("#!/bin/sh\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: runs ? 0o755 : 0o644], ofItemAtPath: file.path)
        return file.path
    }

    @Test("A name is found in the order of the PATH")
    func order() async throws {
        try await withFolders { first, second in
            let name = "astra-sample-program"
            let environment = ["PATH": "\(first.path):\(second.path)"]
            #expect(CapabilityProgramFinder.path(of: name, environment: environment) == nil)
            let later = try write(name, in: second)
            #expect(CapabilityProgramFinder.path(of: name, environment: environment) == later)
            let earlier = try write(name, in: first)
            #expect(CapabilityProgramFinder.path(of: name, environment: environment) == earlier)
        }
    }

    @Test("A folder and a file that cannot run are no programs")
    func notPrograms() async throws {
        try await withFolders { first, second in
            let name = "astra-sample-program"
            try FileManager.default.createDirectory(at: first.appendingPathComponent(name), withIntermediateDirectories: true)
            let text = try write(name, in: second, runs: false)
            let environment = ["PATH": "\(first.path):\(second.path)"]
            #expect(CapabilityProgramFinder.path(of: name, environment: environment) == nil)
            #expect(CapabilityProgramFinder.path(of: text, environment: environment) == nil)
            #expect(CapabilityProgramFinder.path(of: first.path, environment: environment) == nil)
        }
    }

    @Test("A whole path is taken as it is, and only the first word is the program")
    func wholePath() async throws {
        try await withFolders { first, _ in
            let path = try write("astra-sample-program", in: first)
            #expect(CapabilityProgramFinder.path(of: path, environment: [:]) == path)
            #expect(await CapabilityProgramFinder.path(of: "\(path) --plain") == path)
            #expect(await CapabilityProgramFinder.path(of: "./astra-sample-program") == nil)
            #expect(await CapabilityProgramFinder.path(of: "  ") == nil)
        }
    }
}
