//
//  SMBURLParser.swift
//  Nova
//
//  Pure parsing for SMB server input: accepts a hostname, IP, or full path (with
//  or without an smb:// scheme) and splits it into server / share / path. Kept
//  separate from the view so it can be unit tested.
//

import Foundation
import Darwin

enum SMBURLParser {

    struct Parsed: Equatable {
        var host: String
        var share: String?
        var path: String?
    }

    /// Parses a raw server string into host / share / path. Accepts a bare host,
    /// a host with a scheme (smb://host), and a full path (smb://host/share/sub).
    /// Returns nil only when there's no usable host at all.
    static func parse(_ raw: String) -> Parsed? {
        var s = raw.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }

        // Strip a scheme if present.
        for scheme in ["smb://", "smb:\\\\", "cifs://", "//"] {
            if s.lowercased().hasPrefix(scheme.lowercased()) {
                s = String(s.dropFirst(scheme.count))
                break
            }
        }

        // Trim any leading/trailing slashes left over (e.g. "smb://host/").
        while s.hasPrefix("/") { s.removeFirst() }
        while s.hasSuffix("/") { s.removeLast() }
        guard !s.isEmpty else { return nil }

        guard s.contains("/") else {
            // Host only — always return it (the scheme/slashes are stripped).
            return Parsed(host: s, share: nil, path: nil)
        }

        let parts = s.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let server = parts.first, !server.isEmpty else { return nil }
        let share = parts.count >= 2 ? parts[1] : nil
        let path = parts.count >= 3 ? "/" + parts[2...].joined(separator: "/") : nil
        return Parsed(host: server, share: share, path: path)
    }
}

/// Keep explicitly configured routes intact. In particular, never replace an
/// owner's known Tailscale IP with a reverse-DNS guess that may not resolve on
/// a different device or may identify a different endpoint.
enum SMBHostResolver {
    static func isTailscaleName(_ host: String) -> Bool {
        host.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .hasSuffix(".ts.net")
    }

    static func endpointURL(for enteredHost: String) -> URL? {
        let value = enteredHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        func validV6(_ host: String) -> Bool {
            var address = in6_addr()
            return host.withCString { inet_pton(AF_INET6, $0, &address) } == 1
        }
        func validPort(_ port: Substring) -> Bool {
            !port.isEmpty && port.utf8.allSatisfy { (48...57).contains($0) }
                && Int(port).map { (1...65535).contains($0) } == true
        }

        if validV6(value) { return URL(string: "smb://[\(value)]") }
        if value.hasPrefix("["), let close = value.firstIndex(of: "]") {
            guard validV6(String(value[value.index(after: value.startIndex)..<close])) else { return nil }
            let suffix = value[value.index(after: close)...]
            guard suffix.isEmpty || (suffix.hasPrefix(":") && validPort(suffix.dropFirst())) else { return nil }
            return URL(string: "smb://\(value)")
        }

        // Accept a host with an optional explicit port, not URL credentials,
        // alternate hosts, user data, paths, queries or fragments.
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard let host = parts.first, !host.isEmpty, parts.count <= 2,
              parts.count == 1 || validPort(parts[1]),
              host.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                      || $0 == 45 || $0 == 46 || $0 == 95
              }) else { return nil }
        return URL(string: "smb://\(value)")
    }

    static func isNameResolutionFailure(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && [NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed].contains(ns.code) {
            return true
        }
        // libsmb2 may surface a DNS failure as generic POSIX EIO. Never classify
        // by that numeric code alone: it also represents unrelated failures.
        let text = ns.localizedDescription.lowercased()
        return text.contains("can not resolve into ipv4/v6")
            || text.contains("cannot resolve into ipv4/v6")
            || text.contains("name or service not known")
            || text.contains("nodename nor servname provided")
            || text.contains("temporary failure in name resolution")
    }
}
