import Foundation
import Security
@main struct ChatGPTJWTChecks {
 static func main() throws {
  let privateKey = SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, nil)!
  let publicKey = SecKeyCopyPublicKey(privateKey)!
  let raw = SecKeyCopyExternalRepresentation(publicKey, nil)! as Data
  func read(_ bytes: Data, _ cursor: inout Int) -> Data {
   cursor += 1; var count = Int(bytes[cursor]); cursor += 1
   if count & 128 != 0 { let width = count & 127; count = 0; for _ in 0..<width { count = count * 256 + Int(bytes[cursor]); cursor += 1 } }
   let value = bytes.subdata(in: cursor..<(cursor+count)); cursor += count; return value
  }
  var cursor = 0; let sequence = read(raw, &cursor); cursor = 0
  var n = read(sequence, &cursor); if n.first == 0 { n.removeFirst() }; let e = read(sequence, &cursor)
  let jwks = try JSONSerialization.data(withJSONObject: ["keys": [["kid":"test", "kty":"RSA", "alg":"RS256", "n":ChatGPTAuthorization.base64URL(n), "e":ChatGPTAuthorization.base64URL(e)]]])
  let now = Date(timeIntervalSince1970: 1800000000)
  let base: [String:Any] = ["iss":"https://auth.openai.com", "aud":"oaiapp_test", "sub":"synthetic", "nonce":"expected", "exp":1800003600]
  func jwt(_ claims: [String:Any]) throws -> String {
   let header = ChatGPTAuthorization.base64URL(Data(#"{"alg":"RS256","kid":"test"}"#.utf8))
   let payload = ChatGPTAuthorization.base64URL(try JSONSerialization.data(withJSONObject:claims))
   let message = Data("\(header).\(payload)".utf8)
   let signature = SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, nil)! as Data
   return "\(header).\(payload).\(ChatGPTAuthorization.base64URL(signature))"
  }
  let token = try jwt(base)
  let identity = try ChatGPTAuthorization.verifyIdentity(token, jwks: jwks, clientID:"oaiapp_test", nonce:"expected", now:now)
  precondition(identity.0 == "synthetic")
  for (field, value) in [("iss", "https://wrong.example" as Any), ("aud","wrong"), ("nonce","wrong"), ("exp", 1799999999)] {
   var claims = base; claims[field] = value
   do { _ = try ChatGPTAuthorization.verifyIdentity(jwt(claims), jwks:jwks, clientID:"oaiapp_test", nonce:"expected", now:now); fatalError("Invalid claim accepted") } catch {}
  }
  var claims = base; claims.removeValue(forKey:"nonce")
  do { _ = try ChatGPTAuthorization.verifyIdentity(jwt(claims), jwks:jwks, clientID:"oaiapp_test", nonce:"expected", now:now); fatalError("Missing nonce accepted") } catch {}
  var parts = token.split(separator:".").map(String.init); parts[2] = ChatGPTAuthorization.base64URL(Data(repeating: 0, count:256))
  do { _ = try ChatGPTAuthorization.verifyIdentity(parts.joined(separator:"."), jwks:jwks, clientID:"oaiapp_test", nonce:"expected", now:now); fatalError("Invalid signature accepted") } catch {}
  print("Generated RSA signature and issuer/audience/expiry/nonce checks passed")
 }
}
