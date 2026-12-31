//
//  PreviousSchema.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import SwiftData

/// The models as they were before ordered headers, the truncation flag and the stored size.
enum PreviousSchema {
    @Model
    final class RecordGroup {
        @Attribute(.unique) var host: String
        @Relationship(deleteRule: .cascade, inverse: \PreviousSchema.Record.host) var records: [PreviousSchema.Record]

        init(host: String, records: [PreviousSchema.Record]) {
            self.host = host
            self.records = records
        }
    }

    @Model
    final class Record {
        @Attribute(.unique) var id = UUID()
        var capturedAt: Date = Date()
        var method: String
        var path: String
        var host: PreviousSchema.RecordGroup?
        @Relationship(deleteRule: .cascade) var request: PreviousSchema.Request
        @Relationship(deleteRule: .cascade) var response: PreviousSchema.Response

        init(method: String, path: String, request: PreviousSchema.Request, response: PreviousSchema.Response) {
            self.method = method
            self.path = path
            self.request = request
            self.response = response
        }
    }

    @Model
    final class Request {
        @Attribute(.unique) var id = UUID()
        var version = "HTTP/1.1"
        var host: String
        var path: String
        var header: Data
        var method = "GET"
        var data: Data?

        init(host: String, path: String, header: Data, data: Data?) {
            self.host = host
            self.path = path
            self.header = header
            self.data = data
        }
    }

    @Model
    final class Response {
        @Attribute(.unique) var id = UUID()
        var header: Data
        var data: Data?
        var code: UInt = 200
        var phrase = "OK"

        init(header: Data, data: Data?) {
            self.header = header
            self.data = data
        }
    }

    @MainActor
    static func write(to url: URL) throws {
        let container = try ModelContainer(
            for: PreviousSchema.RecordGroup.self, PreviousSchema.Record.self,
            configurations: ModelConfiguration(url: url, cloudKitDatabase: .none),
        )
        let record = try PreviousSchema.Record(
            method: "GET", path: "/old",
            request: .init(
                host: "example.com", path: "/old", header: JSONSerialization.data(withJSONObject: ["Host": "example.com"]), data: Data("body".utf8),
            ),
            response: .init(
                header: JSONSerialization.data(withJSONObject: ["Set-Cookie": "a=1; Path=/; b=2; Secure"]), data: Data("ok".utf8),
            ),
        )
        container.mainContext.insert(PreviousSchema.RecordGroup(host: "example.com", records: [record]))
        try container.mainContext.save()
    }
}
