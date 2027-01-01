import Foundation
import Testing
import WebKit
@testable import ASTRA

/// At Ask, an approved click must not reach another record when a list changes
/// its order. These run the script of the snapshot in a real page.
@Suite("The record of a control of a page")
@MainActor
struct BrowserRecordScriptTests {
    private static let long = String(repeating: "x ", count: 2_000)

    @Test("Two records that change places are not the same, whatever the page shows of them", arguments: [
        // A row that shows its name, also at the end of a long text.
        "<table><tr><td>Account aaF</td><td><button>Delete</button></td></tr><tr><td>Account afa</td><td><button>Delete</button></td></tr></table>",
        "<ul><li>\(long) 1<button>Delete</button></li><li>\(long) 2<button>Delete</button></li></ul>",
        // The same text, and a number that nobody sees.
        "<table><tr data-record-id=1><td>Alex</td><td><button>Delete</button></td></tr><tr data-record-id=2><td>Alex</td><td><button>Delete</button></td></tr></table>",
        "<div role=listitem row-id=1>Alex<button>Delete</button></div><div role=listitem row-id=2>Alex<button>Delete</button></div>",
        "<ul><li>Alex<form><input type=hidden name=id value=1><button>Delete</button></form></li><li>Alex<form><input type=hidden name=id value=2><button>Delete</button></form></li></ul>",
        "<ul><li>Alex<button onclick='go(1)'>Delete</button></li><li>Alex<button onclick='go(2)'>Delete</button></li></ul>",
        // Cards, which say nothing about themselves.
        "<div><div><p>Alex</p><p><button>Delete</button></p></div><div><p>Sam</p><p><button>Delete</button></p></div></div>",
        "<div><div><a href='/1'>Alex</a><button>Delete</button></div><div><a href='/2'>Alex</a><button>Delete</button></div></div>",
        "<div><button data-id=1>Delete</button><button data-id=2>Delete</button></div>",
        // A list of actions, which does not say whose they are.
        "<div><div><b>Alex</b><menu><li><button>Delete</button></menu></div><div><b>Sam</b><menu><li><button>Delete</button></menu></div></div>",
        "<table><tr><td>Alex<td><ul><li><button>Delete</button></ul></tr><tr><td>Sam<td><ul><li><button>Delete</button></ul></tr></table>"
    ])
    func moved(html: String) async throws {
        let page = try await Page(html)
        let before = try await page.records(of: "button")
        try #require(before.count == 2)
        #expect(before[0] != before[1] && !before.contains(""), "\(html)")
        #expect(try await page.records(of: "button") == before)
        try await page.run("const list = document.querySelector('button').closest('tr, div > div, body > ul > li, [role=listitem], [data-id]'); list.parentElement.append(list);")
        #expect(try await page.records(of: "button") == [before[1], before[0]], "\(html)")
    }

    @Test("A record in a part of its own (`shadowRoot`) is known too")
    func shadow() async throws {
        let page = try await Page("<div id=list></div>")
        try await page.run("""
        for (const name of ["Alex", "Sam"]) {
          const card = document.createElement("x-card");
          card.setAttribute("role", "group");
          card.attachShadow({ mode: "open" }).innerHTML = "<p>" + name + "</p><button>Delete</button>";
          document.getElementById("list").append(card);
        }
        """)
        let before = try await page.records(of: "button")
        try #require(before.count == 2)
        #expect(before[0] != before[1] && !before.contains(""))
        try await page.run("const list = document.getElementById('list'); list.append(list.firstElementChild);")
        #expect(try await page.records(of: "button") == [before[1], before[0]])
    }

    @Test("A record stays the same while the mouse is on it and the person or the agent writes in it")
    func sameRecord() async throws {
        let page = try await Page("""
        <ul><li data-state=closed>Alex<input placeholder=Note><button>Delete</button></li><li>Sam<input placeholder=Note><button>Delete</button></li></ul>
        """)
        let before = try await page.records(of: "button")
        try await page.run("""
        const row = document.querySelector("li"), field = row.querySelector("input");
        row.className = "hover"; row.dataset.state = "open"; row.dataset.hover = "";
        field.value = "typed"; field.setAttribute("value", "typed");
        """)
        #expect(try await page.records(of: "button") == before)
    }

    @Test("A window that asks about another record is another one", arguments: [
        "<dialog open><p>Delete <b>Alex</b>?</p><button>Delete</button></dialog>",
        "<div role=dialog><p>Delete <b>Alex</b>?</p><ul><li><button>Delete</button></li></ul></div>",
        "<form><input type=hidden name=attributes value=1><b>Alex</b><button>Delete</button></form>"
    ])
    func window(html: String) async throws {
        let page = try await Page(html)
        let before = try await page.records(of: "button")
        #expect(before.count == 1 && before != [""])
        #expect(try await page.records(of: "button") == before)
        try await page.run("document.querySelector('b').textContent = 'Sam';")
        #expect(try await page.records(of: "button") != before)
    }

    @Test("A control outside a list has no record")
    func noRecord() async throws {
        let page = try await Page("""
        <header><nav><button>Search</button></nav></header><main><p>Text</p><button>Search</button><button>Save</button></main>
        """)
        #expect(try await page.records(of: "button") == ["", "", ""])
    }

    /// A page of a test that loads nothing from anywhere.
    @MainActor
    private final class Page {
        private let view: WKWebView

        init(_ html: String) async throws {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            view = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
            view.loadHTMLString("<!doctype html><title>Test</title><body>" + html, baseURL: nil)
            for _ in 0..<1_000 {
                let state = try? await view.evaluateJavaScript("document.title + document.readyState") as? String
                if state == "Testcomplete" { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw CocoaError(.featureUnsupported)
        }

        func run(_ script: String) async throws { _ = try await view.evaluateJavaScript("(() => { \(script) })(); 1") }

        /// In the order of the page.
        func records(of tag: String) async throws -> [String] {
            let json = try #require(try await view.evaluateJavaScript(BrowserAutomationScripts.snapshotScript) as? String)
            let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            let controls = try #require(object["controls"] as? [[String: Any]]).filter { $0["tag"] as? String == tag }
            func place(_ control: [String: Any]) -> (Double, Double) {
                let bounds = control["bounds"] as? [String: Any]
                return (bounds?["y"] as? Double ?? 0, bounds?["x"] as? Double ?? 0)
            }
            return controls.sorted { place($0) < place($1) }.compactMap { $0["record"] as? String }
        }
    }
}
