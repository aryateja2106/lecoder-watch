// LeSearchCloud.swift — send a problem report to Supabase over URLSession, only when the person taps Send. There are no accounts.
import Foundation
import UIKit

struct FeedbackReport {
    let kind: String
    let title: String
    let body: String
    let contactEmail: String?
    let bundle: String?
    let attachment: (data: Data, ext: String, mime: String)?
}

struct CloudError: Error, LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

enum LeSearchCloud {
    static let SUPABASE_URL = "https://zmisjteztezaqfflwbgf.supabase.co"
    static let SUPABASE_ANON_KEY = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InptaXNqdGV6dGV6YXFmZmx3YmdmIiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODM3NDQ2MzMsImV4cCI6MjA5OTMyMDYzM30.9I0_eaLYkvISZX6pkrWDeZywBHortnzQoz35omgk_6I"

    private static let urlSession = URLSession.shared

    /// Builds up to 0.8.0 (3) offered an optional account and kept its session here. Accounts
    /// are gone, so a phone that had signed in must not keep a token nothing uses.
    static func forgetOldAccount() { SecureStore.delete("cloud.session") }

    static func sendFeedback(_ report: FeedbackReport) async throws -> UUID {
        let title = report.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...200).contains(title.count) else {
            throw CloudError(reason: "Add a title of 200 characters or fewer.")
        }
        guard report.body.count <= 20_000 else {
            throw CloudError(reason: "The report note must be 20,000 characters or fewer.")
        }
        guard ["bug", "idea", "other"].contains(report.kind) else {
            throw CloudError(reason: "Choose a valid report kind.")
        }

        let id = UUID()
        let idString = id.uuidString.lowercased()
        var attachmentName: String?
        if let attachment = report.attachment {
            guard attachment.data.count <= 50 * 1_024 * 1_024 else {
                throw CloudError(reason: "Attachments must be 50 MB or smaller.")
            }
            let allowed = ["png": "image/png", "jpg": "image/jpeg", "mov": "video/quicktime", "mp4": "video/mp4"]
            guard allowed[attachment.ext] == attachment.mime else {
                throw CloudError(reason: "That attachment type is not supported.")
            }
            attachmentName = "\(idString).\(attachment.ext)"
            try await upload(attachment.data, named: attachmentName!, mime: attachment.mime)
        }

        let systemVersion = await MainActor.run { UIDevice.current.systemVersion }
        var body: [String: Any] = [
            "id": idString,
            "kind": report.kind,
            "title": title,
            "body": report.body,
            "app_version": BuildInfo.version,
            "app_build": BuildInfo.build,
            "device": deviceIdentifier,
            "os": "iOS \(systemVersion)",
            "source": "app",
        ]
        if let email = report.contactEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty { body["contact_email"] = email }
        if let attachmentName { body["attachment"] = attachmentName }
        if let bundle = report.bundle { body["bundle"] = bundle }

        var request = try request(path: "/rest/v1/feedback", method: "POST", json: body)
        request.setValue("return=minimal", forHTTPHeaderField: "Prefer")
        let (data, response) = try await Self.data(for: request)
        guard response.statusCode == 201 else { throw serverError(data: data, status: response.statusCode) }
        return id
    }

    private static func upload(_ data: Data, named name: String, mime: String) async throws {
        var request = try request(path: "/storage/v1/object/feedback-attachments/\(name)", method: "POST")
        request.setValue(mime, forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let (responseData, response) = try await Self.data(for: request)
        guard response.statusCode == 200 else { throw serverError(data: responseData, status: response.statusCode) }
    }

    private static func serverError(data: Data, status: Int) -> CloudError {
        let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let message = payload?["message"] as? String ?? payload?["msg"] as? String ?? payload?["error_description"] as? String
        return CloudError(reason: message ?? "LeSearch AI returned an error (\(status)).")
    }

    private static func request(path: String, method: String, json: Any? = nil) throws -> URLRequest {
        guard let url = URL(string: SUPABASE_URL + path) else { throw CloudError(reason: "The LeSearch AI service address is invalid.") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(SUPABASE_ANON_KEY, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(SUPABASE_ANON_KEY)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        return request
    }

    private static func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await urlSession.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw CloudError(reason: "LeSearch AI returned an invalid response.") }
            return (data, response)
        } catch let error as CloudError { throw error }
        catch { throw CloudError(reason: "Couldn't reach LeSearch AI. \(error.localizedDescription)") }
    }

    private static var deviceIdentifier: String {
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: &system.machine) { bytes in
            String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8) ?? "unknown"
        }
    }
}
