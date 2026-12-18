import Foundation
import Testing
@testable import HermesKit

@Suite(.timeLimit(.minutes(1)))
struct ConnectionIconsTests {
    private func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    private func card(_ text: String) throws -> ConnectionRequest {
        try #require(ConnectionRequest(payload: try json(text)))
    }

    private let png = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="

    @Test func onlyCredentialFreeHTTPSAndInlineRasterAreSources() {
        #expect(ConnectionIcons.source(" https://cdn.example.com/notion.png ") == "https://cdn.example.com/notion.png")
        #expect(ConnectionIcons.source("https://cdn.example.com/a.png?size=64") != nil)
        #expect(ConnectionIcons.source(png) == png)
        #expect(ConnectionIcons.source("data:image/webp;base64,UklGRg==") != nil)
        for bad in ["http://cdn.example.com/a.png", "https://user:pw@cdn.example.com/a.png", "https://cdn.example.com/a.png?token=abc",
                    "https://cdn.example.com/a.png?access_token=abc", "https://cdn.example.com/a.png?X-Amz-Signature=abc",
                    "https://cdn.example.com/a.png?apiKey=abc", "https://cdn.example.com/[REDACTED]", "file:///etc/hosts",
                    "javascript:alert(1)", "data:image/svg+xml;base64,PHN2Zz48L3N2Zz4=", "data:image/png,rawbytes",
                    "data:text/html;base64,PGI+", "data:image/png;base64,", "", "/relative.png",
                    "data:image/png;base64," + String(repeating: "A", count: ConnectionIcons.maxInlineLength)] {
            #expect(ConnectionIcons.source(bad) == nil, "\(bad.prefix(80))")
        }
    }

    @Test func aRowsLogoAndMCPIconsAreReadRasterFirst() throws {
        let read = try card(#"""
        {"op_id":"op-1","seq":1,"targets":[
          {"name":"notion","kind":"connector","action":"connect","state":"pending","logo_url":"https://cdn.example.com/notion.png",
           "connect_url":"https://auth.example.com/start?state=s3cret"},
          {"name":"charts","kind":"mcp","action":"install","state":"pending",
           "launch":{"kind":"remote","target":"https://mcp.charts.example:8443/v1/sse?k=[REDACTED]"},
           "icons":[{"src":"https://charts.example/icon.svg","mimeType":"image/svg+xml"},
                    {"src":"\#(png)","mimeType":"image/png","sizes":["48x48"],"theme":"light"},
                    {"src":"http://charts.example/plain.png"}]},
          {"name":"fs","kind":"mcp","action":"install","state":"pending","launch":{"kind":"stdio","target":"npx fs"}},
          {"name":"local","kind":"mcp","action":"install","state":"pending","launch":{"kind":"remote","target":"https://localhost:9000/mcp"}},
          {"name":"plain","kind":"mcp","action":"install","state":"pending","launch":{"kind":"remote","target":"http://charts.example/mcp"}}]}
        """#)
        let rows = Dictionary(uniqueKeysWithValues: read.targets.map { ($0.name, $0) })
        #expect(rows["notion"]?.iconSources == ["https://cdn.example.com/notion.png"])
        // Raster before SVG, a plain-http icon dropped, the server's own favicon (origin only) last.
        #expect(rows["charts"]?.iconSources == [png, "https://charts.example/icon.svg", "https://mcp.charts.example:8443/favicon.ico"])
        #expect(rows["fs"]?.iconSources == [])
        #expect(rows["local"]?.iconSources == [])
        #expect(rows["plain"]?.iconSources == [])
        // The sign-in link is never a logo.
        #expect(!read.targets.flatMap(\.iconSources).contains { $0.contains("auth.example.com") || $0.contains("s3cret") })
    }

    @Test func anUpdateThatLeavesTheLogoOutKeepsIt() throws {
        let request = try card(#"""
        {"op_id":"op-2","seq":1,"targets":[
          {"name":"notion","kind":"connector","action":"connect","state":"pending","logoUrl":"https://cdn.example.com/notion.png"},
          {"name":"charts","kind":"mcp","action":"install","state":"pending","launch":{"kind":"remote","target":"https://old.example/mcp"},
           "icons":[{"src":"https://charts.example/icon.png"}]}]}
        """#)
        let update = try card(#"""
        {"op_id":"op-2","seq":2,"targets":[
          {"name":"notion","kind":"connector","action":"connect","state":"connected"},
          {"name":"charts","kind":"mcp","action":"install","state":"initiated","launch":{"kind":"remote","target":"https://new.example/mcp"}},
          {"name":"later","kind":"mcp","action":"install","state":"pending"}]}
        """#)
        let now = try #require(request.updated(by: update))
        #expect(now.targets[0].state == .connected && now.targets[0].iconSources == ["https://cdn.example.com/notion.png"])
        // The given icon stays; the favicon follows where the server is reached now.
        #expect(now.targets[1].iconSources == ["https://charts.example/icon.png", "https://new.example/favicon.ico"])
        #expect(now.targets[2].iconSources == [])
        // A newer logo comes first.
        let newer = try card(#"{"op_id":"op-2","seq":3,"targets":[{"name":"notion","kind":"connector","action":"connect","state":"connected","logo_url":"https://cdn.example.com/n2.png"}]}"#)
        #expect(now.updated(by: newer)?.targets[0].iconSources == ["https://cdn.example.com/n2.png", "https://cdn.example.com/notion.png"])
    }

    @Test func theCatalogGivesLogosAndFillsConnectorRows() throws {
        let catalog = ConnectorCatalogEntry.catalog(from: try json(#"""
        {"connectors":[
          {"slug":"notion","name":"Notion","description":"Docs","category":"productivity","logo_url":"https://cdn.example.com/notion.png"},
          {"slug":"notion","name":"Again","description":"","category":""},
          {"slug":"linear","name":"","description":"Issues","category":"dev","logo_url":null},
          {"slug":"bad","name":"Bad","description":"","category":"","logo_url":"https://cdn.example.com/x.png?sig=abc"},
          {"name":"no slug"}]}
        """#))
        #expect(catalog.map(\.slug) == ["notion", "linear", "bad"])
        #expect(catalog[0] == ConnectorCatalogEntry(slug: "notion", name: "Notion", description: "Docs", category: "productivity",
                                                    iconSources: ["https://cdn.example.com/notion.png"]))
        #expect(catalog[1].name == "linear" && catalog[1].iconSources.isEmpty)
        #expect(catalog[2].iconSources.isEmpty)

        let request = try card(#"""
        {"op_id":"op-3","seq":1,"targets":[
          {"name":"notion","kind":"connector","action":"connect","state":"pending"},
          {"name":"linear","kind":"connector","action":"connect","state":"pending","logo_url":"https://own.example/l.png"},
          {"name":"notion-mcp","kind":"mcp","action":"install","state":"pending"}]}
        """#).withIcons(from: catalog)
        #expect(request.targets.map(\.iconSources) == [["https://cdn.example.com/notion.png"], ["https://own.example/l.png"], []])
        #expect(request.opID == "op-3" && request.seq == 1)
    }

    @Test func theCatalogIsAskedForPerProfile() async throws {
        let (gateway, endpoint) = try await FakeGateway.start { id, method in
            [#"{"jsonrpc":"2.0","id":\#(id),"result":{"connectors":[{"slug":"notion","name":"Notion","description":"","category":"","logo_url":"https://cdn.example.com/n.png"}]}}"#]
        }
        defer { gateway.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "t")
        await client.connect()
        let entries = try await client.connectorCatalog(profile: "work")
        #expect(entries.map(\.iconSources) == [["https://cdn.example.com/n.png"]])
        #expect(gateway.params(of: "connectors.catalog").first?["profile"] as? String == "work")
    }

    @Test func aCatalogRefusalCarriesItsReason() async throws {
        let (gateway, endpoint) = try await FakeGateway.start { id, method in
            [#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":5030,"message":"Connector catalog is unavailable.","data":{"reason":"CATALOG_UNAVAILABLE"}}}"#]
        }
        defer { gateway.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "t")
        await client.connect()
        await #expect(throws: GatewayClient.ConnectionRefusal(code: 5030, reason: "CATALOG_UNAVAILABLE", message: "Connector catalog is unavailable.")) {
            _ = try await client.connectorCatalog(profile: "default")
        }
    }
}
