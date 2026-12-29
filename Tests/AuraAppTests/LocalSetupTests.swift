import Foundation
import Testing
@testable import AuraApp

@Suite @MainActor struct LocalSetupTests {
    private func dir() throws -> URL {
        let root=FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        return root.resolvingSymlinksInPath()
    }
    private func fake(_ folder: URL, _ body: String) throws -> URL {
        let file=folder.appending(path:"setup.sh")
        try Data(("#!/bin/zsh -f\n"+body).utf8).write(to:file)
        try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:file.path)
        return file
    }
    @Test func selectedFilesAreActivatedOnceAndOnlyAfterAllChecks() async throws {
        let root=try dir();defer { try? FileManager.default.removeItem(at:root) }
        let job=LocalSetupJob();var events:[String]=[]
        await job.run(catalog:.init(root:root),runtime:false,model:false,script:nil,preflight:{ events.append("probe") },validate:{ events.append("inspect") },apply:{ events.append("apply") })
        #expect(events==["probe","inspect","apply"]);#expect(job.stage == .finished)
        #expect(try FileManager.default.contentsOfDirectory(atPath:root.path).isEmpty)
    }
    @Test func wrongPythonPreventsDownloadAndActivation() async throws {
        let root=try dir();defer { try? FileManager.default.removeItem(at:root) }
        let job=LocalSetupJob(), script=try fake(root,"touch \"$3/should-not-run\"");var applied=false
        await job.run(catalog:.init(root:root),runtime:false,model:true,script:script,preflight:{ try await job.probe(python:"/usr/bin/python3") },validate:{ Issue.record("unexpected") },apply:{ applied=true })
        if case .failed=job.stage {} else { Issue.record("expected runtime error") }
        #expect(!FileManager.default.fileExists(atPath:root.appending(path:"should-not-run").path));#expect(!applied)
    }
    @Test func usesTwoFixedStagesAndStopsWhenRuntimeFails() async throws {
        let root=try dir();defer { try? FileManager.default.removeItem(at:root) }
        let job=LocalSetupJob(), script=try fake(root,"print -r -- \"$1\" >> \"$3/calls\"\nprint -r -- libraries-failed > \"$4\"\nexit 2");var applied=false
        await job.run(catalog:.init(root:root),runtime:true,model:true,script:script,validate:{},apply:{applied=true})
        #expect(!applied);#expect(try String(contentsOf:root.appending(path:"calls"),encoding:.utf8)=="--runtime\n")
        if case .failed(let reason)=job.stage { #expect(reason.contains("Python")) } else { Issue.record("expected setup error") }
        _=try fake(root,"print -r -- \"$1\" >> \"$3/calls\"\nprint -r -- ready > \"$4\"")
        await job.run(catalog:.init(root:root),runtime:true,model:true,script:script,validate:{},apply:{applied=true})
        #expect(applied);#expect(job.stage == .finished);#expect(try String(contentsOf:root.appending(path:"calls"),encoding:.utf8)=="--runtime\n--runtime\n--model\n")
    }
    @Test func cancelKillsChildAndNeverAdoptsPartialSetup() async throws {
        let root=try dir();defer { try? FileManager.default.removeItem(at:root) }
        let job=LocalSetupJob(), script=try fake(root,"/bin/sleep 15 &\nprint -r -- $! > \"$3/child\"\nwait")
        var applied=false
        let task=Task { await job.run(catalog:.init(root:root),runtime:true,model:false,script:script,validate:{},apply:{applied=true}) }
        let child=root.appending(path:"child")
        for _ in 0..<100 { if FileManager.default.fileExists(atPath:child.path) { break };try await Task.sleep(for:.milliseconds(20)) }
        let pid=try #require(Int32(String(contentsOf:child,encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines)))
        job.cancel();await task.value;#expect(job.stage == .cancelled);#expect(!applied)
        for _ in 0..<50 { if kill(pid,0) != 0 { break };try await Task.sleep(for:.milliseconds(20)) }
        #expect(kill(pid,0) != 0 && errno==ESRCH)
    }
}
