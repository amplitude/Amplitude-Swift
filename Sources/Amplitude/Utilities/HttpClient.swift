//
//  AnalyticsHttpClient.swift
//
//
//  Created by Marvin Liu on 10/28/22.
//

import Foundation

#if AMPLITUDE_DISABLE_UIKIT
@_spi(Internal) import AmplitudeCoreNoUIKit
#else
@_spi(Internal) import AmplitudeCore
#endif

class AnalyticsHttpClient {
    private let serverZone: ServerZone
    let configuration: Configuration
    let httpClient: any HttpClient
    let logger: (any Logger)?
    let diagnostics: Diagnostics
    let callbackQueue: DispatchQueue

    private lazy var dateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter
    }()

    init(configuration: Configuration, diagnostics: Diagnostics, callbackQueue: DispatchQueue? = nil,
         serverZone: ServerZone) {
        self.serverZone = serverZone
        self.configuration = configuration
        self.diagnostics = diagnostics
        self.logger = configuration.loggerProvider
        self.callbackQueue = callbackQueue ?? .global()

        self.httpClient = configuration.httpClient ?? URLSessionHttpClient(session: Self.makeSession())
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }

    func upload(events: String, completion: @escaping (_ result: Result<Int, Error>) -> Void) -> (@Sendable () -> Void)? {
        do {
            let (requestData, isGzipEncoded) = getRequestData(events: events)
            var request = try getRequest(isGzipEncoded: isGzipEncoded)
            request.httpBody = requestData
            let requestCompletion: @Sendable (Data?, URLResponse?, Error?) -> Void = { [callbackQueue, configuration, logger] data, response, error in
                callbackQueue.async {
                    if let error = error {
                        if Self.shouldMarkOffline(error) {
                            logger?.error(message: "Connection failed with error \(error.sanitizedDescription), marking offline")
                            configuration.offline = true
                        } else {
                            logger?.error(message: "Request failed with error \(error.sanitizedDescription)")
                        }
                        completion(.failure(error))
                    } else if let httpResponse = response as? HTTPURLResponse {
                        switch httpResponse.statusCode {
                        case 1..<300:
                            completion(.success(httpResponse.statusCode))
                            logger?.debug(message: "Successfully completed request")
                        default:
                            logger?.error(message: Self.describeFailedResponse(httpResponse, data: data))
                            completion(.failure(Exception.httpError(code: httpResponse.statusCode, data: data)))
                        }
                    } else {
                        completion(.failure(URLError(.badServerResponse)))
                    }
                }
            }
            return httpClient.send(request, completion: requestCompletion)
        } catch {
            logger?.debug(message: "Failed to construct request: \(error.sanitizedDescription)")
            callbackQueue.async {
                completion(.failure(Exception.httpError(code: 500, data: nil)))
            }
        }
        return nil
    }

    func getUrl() -> String {
        if let url = configuration.serverUrl, !url.isEmpty {
            return url
        }
        if serverZone == .EU {
            return configuration.useBatch ? Constants.EU_BATCH_API_HOST : Constants.EU_DEFAULT_API_HOST
        }
        return configuration.useBatch ? Constants.BATCH_API_HOST : Constants.DEFAULT_API_HOST
    }

    func getRequest(isGzipEncoded: Bool) throws -> URLRequest {
        let url = getUrl()

        let requestUrl: URL?
#if compiler(>=5.9)
        if #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) {
            requestUrl = URL(string: url, encodingInvalidCharacters: false)
        } else {
            requestUrl = URL(string: url)
        }
#else
        requestUrl = URL(string: url)
#endif

        guard let requestUrl else {
            throw Exception.invalidUrl(url: url)
        }
        var request = URLRequest(url: requestUrl, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.addValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.addValue("application/json", forHTTPHeaderField: "Accept")
        if isGzipEncoded {
            request.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
        }
        return request
    }

    func getRequestData(events: String) -> (data: Data?, isGzipEncoded: Bool) {
        let apiKey = configuration.apiKey
        let clientUploadTime: String = dateFormatter.string(from: getDate())
        var requestPayload = """
            {"api_key":"\(apiKey)","client_upload_time":"\(clientUploadTime)","events":\(events)
            """
        if let minIdLength = configuration.minIdLength {
            requestPayload += """
                ,"options":{"min_id_length":\(minIdLength)}
                """
        }
        if let diagnosticsInfo = diagnostics.extractDiagnosticsToString(), !diagnosticsInfo.isEmpty {
            requestPayload += """
                ,"request_metadata":{"sdk":\(diagnosticsInfo)}
                """
        }
        requestPayload += "}"
        guard let data = requestPayload.data(using: .utf8) else {
            return (nil, false)
        }

        if shouldCompressUploadBody {
            do {
                return (try data.gzipped(), !data.isEmpty)
            } catch {
                logger?.error(message: "Error compressing request body: error \(error.sanitizedDescription)")
                return (data, false)
            }
        } else {
            return (data, false)
        }
    }

    var shouldCompressUploadBody: Bool {
        // Custom servers may not support gzip compression- only enable it if opted in.
        if let serverUrl = configuration.serverUrl, !serverUrl.isEmpty {
            return configuration.enableRequestBodyCompression
        } else {
            return true
        }
    }

    func getDate() -> Date {
        return Date()
    }
}

extension AnalyticsHttpClient {
    private static func shouldMarkOffline(_ error: Error) -> Bool {
        let code: Int
        if let custom = error as? any CustomNSError {
            // A host transport may supply a URL error code. Bridging would also evaluate its userInfo.
            guard type(of: custom).errorDomain == NSURLErrorDomain else { return false }
            code = custom.errorCode
        } else {
            guard type(of: error) is NSError.Type else { return false }
            let nsError = error as NSError
            guard nsError.domain == NSURLErrorDomain else { return false }
            code = nsError.code
        }
        switch code {
        case NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorCannotFindHost,
             NSURLErrorAppTransportSecurityRequiresSecureConnection, NSURLErrorNotConnectedToInternet, NSURLErrorBadURL:
            return true
        default:
            return false
        }
    }

    /// Fields of Amplitude's error response that map field names to the indices of affected events.
    private static let eventFieldErrorKeys = ["events_with_invalid_fields", "events_with_missing_fields"]

    /// A proxy or custom endpoint controls the response, including its headers and JSON field names.
    static func describeFailedResponse(_ response: HTTPURLResponse, data: Data?) -> String {
        let mime = response.mimeType?.lowercased() ?? ""
        let format = ["application/json", "text/html", "text/plain"].contains(mime) ? mime : "other"
        let summary = "Response failed with code \(response.statusCode) (\(format), \(data?.count ?? 0) bytes)"
        guard let data, let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return summary
        }

        var details: [String] = []
        if let error = json["error"] as? String {
            if error == "Invalid API key" || error.hasPrefix("Invalid API key:") {
                details.append("error: Invalid API key")
            } else if error == "Request missing required field" {
                details.append("error: Request missing required field")
            }
        }
        if let missing = json["missing_field"] as? String {
            if ["api_key", "events"].contains(missing) {
                details.append("missing_field: \(missing)")
            } else if let field = BaseEvent.CodingKeys(rawValue: missing) {
                details.append("missing_field: \(field.rawValue)")
            }
        }
        for key in eventFieldErrorKeys {
            guard let fields = json[key] as? [String: Any] else { continue }
            let counts = fields.compactMap { name, value -> String? in
                guard let field = BaseEvent.CodingKeys(rawValue: name), let indices = value as? [Int] else { return nil }
                return "\(field.rawValue) (\(indices.count) events)"
            }.sorted()
            if !counts.isEmpty {
                details.append("\(key): \(counts.joined(separator: ", "))")
            }
        }
        return details.isEmpty ? summary : "\(summary): \(details.joined(separator: "; "))"
    }

    enum HttpStatus: Int {
        case SUCCESS = 200
        case BAD_REQUEST = 400
        case TIMEOUT = 408
        case PAYLOAD_TOO_LARGE = 413
        case TOO_MANY_REQUESTS = 429
        case FAILED = 500
    }

    enum Exception: SanitizableError {
        case invalidUrl(url: String)
        case httpError(code: Int, data: Data?)

        var sanitizedDescription: String {
            switch self {
            case .invalidUrl: return "Exception: invalid URL"
            case .httpError(let code, _): return "Exception: HTTP \(code)"
            }
        }
    }
}
