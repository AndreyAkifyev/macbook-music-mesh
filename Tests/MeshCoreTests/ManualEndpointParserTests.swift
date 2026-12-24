import Testing
@testable import MeshCore

@Suite("ManualEndpointParser")
struct ManualEndpointParserTests {

    @Test("Parses IPv4 and hostnames with separate or embedded ports and trims whitespace")
    func ipv4AndHostnameParsing() {
        #expect(
            ManualEndpointParser.parse(hostInput: " 192.168.1.42 ", portInput: " 54321 ")
                == .success(ManualEndpoint(host: "192.168.1.42", port: 54321))
        )
        #expect(
            ManualEndpointParser.parse(hostInput: "  192.168.1.42:54321\n", portInput: "")
                == .success(ManualEndpoint(host: "192.168.1.42", port: 54321))
        )
        #expect(
            ManualEndpointParser.parse(hostInput: "macbook-pro.local:9000", portInput: " ")
                == .success(ManualEndpoint(host: "macbook-pro.local", port: 9000))
        )
        // Explicit port field overrides embedded port if both are entered
        #expect(
            ManualEndpointParser.parse(hostInput: "192.168.1.42:1111", portInput: "2222")
                == .success(ManualEndpoint(host: "192.168.1.42", port: 2222))
        )
    }

    @Test("Parses bracketed and bare IPv6 endpoints cleanly")
    func ipv6Parsing() {
        #expect(
            ManualEndpointParser.parse(hostInput: "[::1]:54321", portInput: "")
                == .success(ManualEndpoint(host: "::1", port: 54321))
        )
        #expect(
            ManualEndpointParser.parse(hostInput: " [fe80::1%en0]:8080 ", portInput: "")
                == .success(ManualEndpoint(host: "fe80::1%en0", port: 8080))
        )
        #expect(
            ManualEndpointParser.parse(hostInput: "[::1]", portInput: "54321")
                == .success(ManualEndpoint(host: "::1", port: 54321))
        )
        #expect(
            ManualEndpointParser.parse(hostInput: "::1", portInput: "54321")
                == .success(ManualEndpoint(host: "::1", port: 54321))
        )
        #expect(
            ManualEndpointParser.parse(hostInput: "fe80::a1:b2%en0", portInput: "65535")
                == .success(ManualEndpoint(host: "fe80::a1:b2%en0", port: 65535))
        )
    }

    @Test("Rejects empty hosts, port 0, out-of-range ports, and malformed brackets")
    func invalidInputsRejected() {
        #expect(ManualEndpointParser.parse(hostInput: "   ", portInput: "54321") == .failure(.emptyHost))
        #expect(ManualEndpointParser.parse(hostInput: ":54321", portInput: "") == .failure(.emptyHost))
        #expect(ManualEndpointParser.parse(hostInput: "192.168.1.10", portInput: "0") == .failure(.invalidPort))
        #expect(ManualEndpointParser.parse(hostInput: "192.168.1.10:0", portInput: "") == .failure(.invalidPort))
        #expect(ManualEndpointParser.parse(hostInput: "192.168.1.10", portInput: "65536") == .failure(.invalidPort))
        #expect(ManualEndpointParser.parse(hostInput: "192.168.1.10", portInput: "abc") == .failure(.invalidPort))
        #expect(ManualEndpointParser.parse(hostInput: "::1", portInput: "") == .failure(.invalidPort))
        #expect(ManualEndpointParser.parse(hostInput: "[::1", portInput: "54321") == .failure(.invalidHostFormat))
        #expect(ManualEndpointParser.parse(hostInput: "[]", portInput: "54321") == .failure(.invalidHostFormat))
        #expect(ManualEndpointParser.parse(hostInput: "[::1]extra", portInput: "54321") == .failure(.invalidHostFormat))
        #expect(ManualEndpointParser.parse(hostInput: "192.168.1.1]", portInput: "54321") == .failure(.invalidHostFormat))
    }

    @Test("hasSubmittableInput accurately gates submit button for IPv4 and IPv6")
    func submittableInputGating() {
        #expect(ManualEndpointParser.hasSubmittableInput(hostInput: "", portInput: "") == false)
        #expect(ManualEndpointParser.hasSubmittableInput(hostInput: "192.168.1.10", portInput: "") == false)
        #expect(ManualEndpointParser.hasSubmittableInput(hostInput: "::1", portInput: "") == false)
        #expect(ManualEndpointParser.hasSubmittableInput(hostInput: "[::1]", portInput: "") == false)
        #expect(ManualEndpointParser.hasSubmittableInput(hostInput: ":54321", portInput: "") == false)

        #expect(ManualEndpointParser.hasSubmittableInput(hostInput: "192.168.1.10", portInput: "54321") == true)
        #expect(ManualEndpointParser.hasSubmittableInput(hostInput: "192.168.1.10:54321", portInput: "") == true)
        #expect(ManualEndpointParser.hasSubmittableInput(hostInput: "[::1]:54321", portInput: "") == true)
        #expect(ManualEndpointParser.hasSubmittableInput(hostInput: "::1", portInput: "54321") == true)
    }
}
