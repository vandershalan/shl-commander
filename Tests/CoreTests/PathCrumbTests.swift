import Foundation
import Testing

@testable import ShlCommander

@Suite("Clickable path bar")
struct PathCrumbTests {
    @Test("a folder path splits into one link per ancestor")
    func directory() {
        let crumbs = PanelLocation.directory(URL(fileURLWithPath: "/usr/local/bin")).crumbs
        #expect(crumbs.map(\.text) == ["/", "usr", "/", "local", "/", "bin"])
        #expect(crumbs.map(\.text).joined() == "/usr/local/bin")
        #expect(crumbs[1].target?.containingDirectory.path == "/usr")
        #expect(crumbs[1].selecting == "local", "going up selects the folder left behind")
        #expect(crumbs[2].target == nil, "a separator leads nowhere")
    }

    @Test("an archive path continues past the archive file")
    func archive() {
        let zip = URL(fileURLWithPath: "/tmp/a.zip")
        let crumbs = PanelLocation.archive(archive: zip, path: "x/y").crumbs
        #expect(crumbs.map(\.text).joined() == "/tmp/a.zip/x/y")
        let zipCrumb = crumbs.first { $0.text == "a.zip" }
        #expect(zipCrumb?.target == .archive(archive: zip, path: ""))
    }

    @Test("the root alone is one crumb")
    func root() {
        #expect(PanelLocation.directory(URL(fileURLWithPath: "/")).crumbs.map(\.text) == ["/"])
    }
}
