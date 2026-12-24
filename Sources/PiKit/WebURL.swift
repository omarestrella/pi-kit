import Foundation

/// Splits a URL into the parts the JavaScript `URL` class shows.
enum WebURL {
  static func parse(_ input: String, base: String? = nil) -> [String: String]? {
    let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
    let baseURL = base.flatMap { URL(string: $0) }

    guard base == nil || baseURL != nil,
          let url = URL(string: text.isEmpty ? "#" : text, relativeTo: baseURL)?.absoluteURL,
          let parts = URLComponents(url: url.standardized, resolvingAgainstBaseURL: true),
          let scheme = parts.scheme?.lowercased()
    else {
      return nil
    }

    let isWeb = scheme == "http" || scheme == "https"
    var host = (parts.encodedHost ?? "").lowercased()
    var path = parts.percentEncodedPath

    if isWeb {
      guard let webHost = webHost(host) else {
        return nil
      }
      host = webHost
      path = path.isEmpty ? "/" : path
    }

    let isDefaultPort = parts.port == (scheme == "https" ? 443 : 80) && isWeb

    return [
      "protocol": "\(scheme):",
      "username": parts.percentEncodedUser ?? "",
      "password": parts.percentEncodedPassword ?? "",
      "hostname": host,
      "port": isDefaultPort ? "" : parts.port.map(String.init) ?? "",
      "pathname": path,
      "search": parts.percentEncodedQuery.flatMap { $0.isEmpty ? nil : "?\($0)" } ?? "",
      "hash": parts.percentEncodedFragment.flatMap { $0.isEmpty ? nil : "#\($0)" } ?? "",
    ]
  }

  /// A host whose last label is a number is an IPv4 address, however it is
  /// written: `0x7f.1` is 127.0.0.1. Checks on the host must see the address.
  private static func webHost(_ host: String) -> String? {
    guard !host.isEmpty else {
      return nil
    }

    let last = host.split(separator: ".").last ?? ""

    guard last.wholeMatch(of: #/[0-9]+|0x[0-9a-f]*/#) != nil else {
      return host
    }

    var address = in_addr()
    let trimmed = host.hasSuffix(".") ? String(host.dropLast()) : host

    guard inet_aton(trimmed, &address) != 0 else {
      return nil
    }

    return String(cString: inet_ntoa(address))
  }
}
