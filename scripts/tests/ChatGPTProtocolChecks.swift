import Foundation

@main struct ChatGPTProtocolChecks {
    static func rejected(_ body: () throws -> Void) {
        do { try body(); fatalError("Expected rejection") } catch {}
    }
    static func main() async throws {
        for token in ["", "a.b", "e30.e30.c2ln", "eyJhbGciOiJub25lIn0.e30."] {
            do { _ = try await ChatGPTAuthorization.identity(token, clientID: "oaiapp_test", nonce: "nonce"); fatalError("Unverified JWT accepted") } catch {}
        }
        let redirect = URL(string: "http://127.0.0.1:32123/auth/callback")!
        let valid = URL(string: "http://127.0.0.1:32123/auth/callback?state=expected&code=code&client_id=oaiapp_test")!
        let parsed = try ChatGPTAuthorization.callback(valid, redirect: redirect, state: "expected", clientID: nil)
        precondition(parsed.1 == "oaiapp_test")
        for suffix in ["state=wrong&code=x&client_id=oaiapp_x", "code=x&client_id=oaiapp_x", "state=expected&code=x", "state=expected&code=x&client_id=dynamic_agent_client", "state=expected&state=expected&code=x&client_id=oaiapp_x", "state=expected&error=access_denied&code=x&client_id=oaiapp_x"] {
            rejected { _ = try ChatGPTAuthorization.callback(URL(string: redirect.absoluteString + "?" + suffix)!, redirect: redirect, state: "expected", clientID: nil) }
        }
        rejected { _ = try ChatGPTAuthorization.callback(valid, redirect: redirect, state: "expected", clientID: "oaiapp_other") }
        rejected { _ = try ChatGPTAuthorization.scopes("openid resource.invoke") }
        rejected { _ = try ChatGPTAuthorization.scopes("chatgpt.tokens.use.direct") }
        _ = try ChatGPTAuthorization.scopes("chatgpt.tokens.use.direct resource.invoke")
        let catalog = Data(#"{"models":[{"visibility":"list","slug":"large"},{"visibility":"hidden","slug":"hidden-nano"},{"visibility":"list","slug":"available-mini"}]}"#.utf8)
        let model = try ChatGPTInferenceClient.selectedModel(catalog); precondition(model == "available-mini")
        rejected { _ = try ChatGPTInferenceClient.selectedModel(Data(#"{"models":[]}"#.utf8)) }
        var stream = ChatGPTInferenceClient.StreamParser()
        try stream.consume(#"data: {"type":"response.output_text.delta","delta":"{}"}"#); try stream.consume("")
        rejected { var copy = stream; _ = try copy.finish() }
        try stream.consume(#"data: {"type":"response.completed","response":{"status":"completed"}}"#); try stream.consume("")
        let result = try stream.finish(); precondition(result == "{}")
        rejected { var parser = ChatGPTInferenceClient.StreamParser(); try parser.consume(#"data: {"type":"response.failed"}"#); try parser.consume("") }
        print("ChatGPT protocol checks passed")
    }
}
