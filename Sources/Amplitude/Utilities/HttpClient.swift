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
                        let nsError = error as NSError
                        if nsError.domain == NSURLErrorDomain {
                            switch nsError.code {
                            case NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorCannotFindHost, NSURLErrorAppTransportSecurityRequiresSecureConnection, NSURLErrorNotConnectedToInternet, NSURLErrorBadURL:
                                logger?.error(message: "Connection failed with error \(error.logSummary), marking offline")
                                configuration.offline = true
                            default:
                                logger?.error(message: "Request failed with error \(error.logSummary)")
                            }
                        }
                        completion(.failure(error))
                    } else if let httpResponse = response as? HTTPURLResponse {
                        switch httpResponse.statusCode {
                        case 1..<300:
                            completion(.success(httpResponse.statusCode))
                            logger?.debug(message: "Successfully completed request")
                        default:
                            logger?.error(message: Self.describeFailedResponse(httpResponse,
                                                                               data: data,
                                                                               apiKey: configuration.apiKey))
                            completion(.failure(Exception.httpError(code: httpResponse.statusCode, data: data)))
                        }
                    } else {
                        completion(.failure(URLError(.badServerResponse)))
                    }
                }
            }
            return httpClient.send(request, completion: requestCompletion)
        } catch {
            logger?.debug(message: "Failed to construct request")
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
                logger?.error(message: "Error compressing request body: error \(error.logSummary)")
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
    /// Fields of Amplitude's error response that map field names to the indices of affected events.
    private static let eventFieldErrorKeys = ["events_with_invalid_fields", "events_with_missing_fields"]

    /// Describes a failed upload response for logging, without its raw body.
    ///
    /// The body is never logged: Amplitude's own `400` for a bad key is `Invalid API key: <key>`, and a
    /// proxy may echo request content. For Amplitude's JSON error responses only allow-listed fields
    /// are kept: `error` with the API key masked, `missing_field`, and the field names and event counts
    /// of `events_with_invalid_fields` / `events_with_missing_fields`.
    static func describeFailedResponse(_ response: HTTPURLResponse, data: Data?, apiKey: String) -> String {
        let contentType = response.value(forHTTPHeaderField: "Content-Type") ?? "unknown content type"
        let summary = "Response failed with code \(response.statusCode) (\(contentType), \(data?.count ?? 0) bytes)"
        guard let data,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return summary
        }

        var details: [String] = []
        if let error = json["error"] as? String {
            let masked = apiKey.isEmpty ? error : error.replacingOccurrences(of: apiKey, with: "***")
            details.append("error: \(masked)")
        }
        if let missingField = json["missing_field"] as? String {
            details.append("missing_field: \(missingField)")
        }
        for key in eventFieldErrorKeys {
            guard let fields = json[key] as? [String: Any], !fields.isEmpty else { continue }
            let fieldSummaries = fields.keys.sorted().map { field in
                "\(field) (\((fields[field] as? [Any])?.count ?? 0) events)"
            }
            details.append("\(key): \(fieldSummaries.joined(separator: ", "))")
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

    enum Exception: Error {
        case invalidUrl(url: String)
        case httpError(code: Int, data: Data?)
    }
}
