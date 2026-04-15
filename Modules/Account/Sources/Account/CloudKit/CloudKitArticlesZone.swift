//
//  CloudKitArticlesZone.swift
//  Account
//
//  Created by Maurice Parker on 4/1/20.
//  Copyright © 2020 Ranchero Software, LLC. All rights reserved.
//

import Foundation
import os
import RSParser
import CloudKit
import Articles
import SyncDatabase
import CloudKitSync

final class CloudKitArticlesZone: CloudKitZone {

	private static let logger = cloudKitLogger
	private static let staleStatusRecordInterval: TimeInterval = ArticleStatus.staleIntervalInSeconds
	static let cleanUpLimit = 400
	private static let matchAllPredicate = NSPredicate(format: "creationDate >= %@", Date.distantPast as CVarArg)

	struct StatusRecordInfo {
		let read: Bool
		let starred: Bool
		let creationDate: Date?

		init(record: CKRecord) {
			let readValue = record[CloudKitArticleStatus.Fields.read] as? String ?? "1"
			let starredValue = record[CloudKitArticleStatus.Fields.starred] as? String ?? "0"
			self.read = readValue != "0"
			self.starred = starredValue == "1"
			self.creationDate = record.creationDate
		}
	}

	struct StatusRecordScanResult {
		let total: Int
		let starred: Int
		let unread: Int
		let read: Int
		let stale: Int
		let statusByRecordID: [CKRecord.ID: StatusRecordInfo]
	}

	struct CloudKitArticleStatus: Sendable {
		static let recordType = "ArticleStatus"
		struct Fields {
			static let feedExternalID = "webFeedExternalID"
			static let read = "read"
			static let starred = "starred"
		}
	}

	var zoneID: CKRecordZone.ID

	weak var container: CKContainer?
	weak var database: CKDatabase?
	var delegate: CloudKitZoneDelegate?

	init(container: CKContainer) {
		self.container = container
		self.database = container.privateCloudDatabase
		self.zoneID = CKRecordZone.ID(zoneName: "Articles", ownerName: CKCurrentUserDefaultName)
	}

	@MainActor func refreshArticles() async throws {
		do {
			try await fetchChangesInZone()
		} catch {
			if case CloudKitZoneError.userDeletedZone = error {
				try await createZoneRecord()
				try await refreshArticles()
			} else {
				throw error
			}
		}
	}

	@MainActor func modifyArticles(_ statusUpdates: [CloudKitArticleStatusUpdate]) async throws {
		guard !statusUpdates.isEmpty else {
			return
		}

		var modifyRecords = [CKRecord]()
		var newRecords = [CKRecord]()
		var deleteRecordIDs = [CKRecord.ID]()

		Self.logger.info("CloudKitArticlesZone: modifyArticles count: \(statusUpdates.count, privacy: .public)")

		for statusUpdate in statusUpdates {
			switch statusUpdate.record {
			case .all:
				modifyRecords.append(makeStatusRecord(statusUpdate))
			case .new:
				newRecords.append(makeStatusRecord(statusUpdate))
			case .delete:
				deleteRecordIDs.append(CKRecord.ID(recordName: statusID(statusUpdate.articleID), zoneID: zoneID))
			case .statusOnly:
				modifyRecords.append(makeStatusRecord(statusUpdate))
			}
		}

		do {
			try await modify(recordsToSave: modifyRecords, recordIDsToDelete: deleteRecordIDs)
			try await saveIfNew(newRecords)
		} catch {
			try await handleModifyArticlesError(error, statusUpdates: statusUpdates)
		}
	}

	func deleteArticles(_ feedExternalID: String) async throws {
		let predicate = NSPredicate(format: "webFeedExternalID = %@", feedExternalID)
		let ckQuery = CKQuery(recordType: CloudKitArticleStatus.recordType, predicate: predicate)
		try await delete(ckQuery: ckQuery)
	}

	/// Fetches all status records and builds a map of record ID to status info.
	func fetchStatusRecordMap() async throws -> [CKRecord.ID: StatusRecordInfo] {
		Self.logger.info("CloudKitArticlesZone: fetchStatusRecordMap: querying all ArticleStatus records")
		let predicate = Self.matchAllPredicate
		let desiredKeys = [CloudKitArticleStatus.Fields.read, CloudKitArticleStatus.Fields.starred]
		let ckQuery = CKQuery(recordType: CloudKitArticleStatus.recordType, predicate: predicate)
		let records = try await query(ckQuery, desiredKeys: desiredKeys)
		Self.logger.info("CloudKitArticlesZone: fetchStatusRecordMap: fetched \(records.count, privacy: .public) records")

		var statusByRecordID = [CKRecord.ID: StatusRecordInfo]()
		for record in records {
			statusByRecordID[record.recordID] = StatusRecordInfo(record: record)
		}
		return statusByRecordID
	}

	func scanStatusRecords(progress: @escaping @MainActor @Sendable (StatusRecordScanResult) async -> Void) async throws -> StatusRecordScanResult {

		let cutoffDate = Date(timeIntervalSinceNow: -Self.staleStatusRecordInterval)

		Self.logger.info("CloudKitArticlesZone: scanStatusRecords: querying all ArticleStatus records")
		let predicate = Self.matchAllPredicate
		let desiredKeys = [CloudKitArticleStatus.Fields.read, CloudKitArticleStatus.Fields.starred]
		let ckQuery = CKQuery(recordType: CloudKitArticleStatus.recordType, predicate: predicate)

		var totalCount = 0
		var starredCount = 0
		var unreadCount = 0
		var readCount = 0
		var staleCount = 0
		var pagesCompleted = 0
		var statusByRecordID = [CKRecord.ID: StatusRecordInfo]()

		try await queryPaginated(ckQuery, desiredKeys: desiredKeys) { pageRecords in
			try Task.checkCancellation()
			for record in pageRecords {
				let statusInfo = StatusRecordInfo(record: record)
				statusByRecordID[record.recordID] = statusInfo

				if statusInfo.starred {
					starredCount += 1
				} else if statusInfo.read {
					readCount += 1
				} else {
					unreadCount += 1
				}

				if !statusInfo.starred, let creationDate = statusInfo.creationDate, creationDate < cutoffDate {
					staleCount += 1
				}
			}
			totalCount += pageRecords.count
			pagesCompleted += 1
			await progress(StatusRecordScanResult(total: totalCount, starred: starredCount, unread: unreadCount, read: readCount, stale: staleCount, statusByRecordID: [:]))
		}

		Self.logger.info("CloudKitArticlesZone: scanStatusRecords: fetched \(totalCount, privacy: .public) ArticleStatus records in \(pagesCompleted, privacy: .public) pages — starred: \(starredCount, privacy: .public), unread: \(unreadCount, privacy: .public), read: \(readCount, privacy: .public), stale: \(staleCount, privacy: .public)")
		return StatusRecordScanResult(total: totalCount, starred: starredCount, unread: unreadCount, read: readCount, stale: staleCount, statusByRecordID: statusByRecordID)
	}

	func staleStatusRecordIDsToDelete(from statusByRecordID: [CKRecord.ID: StatusRecordInfo], limit: Int = .max) -> [CKRecord.ID] {
		let cutoffDate = Date(timeIntervalSinceNow: -Self.staleStatusRecordInterval)

		var deleteRecordIDs = [CKRecord.ID]()
		for (recordID, statusInfo) in statusByRecordID {
			if deleteRecordIDs.count >= limit {
				break
			}
			if !statusInfo.starred, let creationDate = statusInfo.creationDate, creationDate < cutoffDate {
				deleteRecordIDs.append(recordID)
			}
		}

		return deleteRecordIDs
	}

	func deleteStaleStatusRecords(from statusByRecordID: [CKRecord.ID: StatusRecordInfo], dryRun: Bool, limit: Int = CloudKitArticlesZone.cleanUpLimit) async throws -> Int {
		let staleIDs = staleStatusRecordIDsToDelete(from: statusByRecordID, limit: limit)
		if staleIDs.isEmpty {
			return 0
		}
		if dryRun {
			Self.logger.info("CloudKitArticlesZone: deleteStaleStatusRecords: DRY RUN — would delete \(staleIDs.count, privacy: .public) stale status records")
			return staleIDs.count
		}
		Self.logger.info("CloudKitArticlesZone: deleteStaleStatusRecords: deleting \(staleIDs.count, privacy: .public) stale status records")
		for batch in staleIDs.chunked(into: Self.cleanUpLimit) {
			try await delete(recordIDs: batch)
		}
		return staleIDs.count
	}
}

private extension CloudKitArticlesZone {

	func statusID(_ id: String) -> String {
		"s|\(id)"
	}

	@MainActor func makeStatusRecord(_ article: Article) -> CKRecord {
		let recordID = CKRecord.ID(recordName: statusID(article.articleID), zoneID: zoneID)
		let record = CKRecord(recordType: CloudKitArticleStatus.recordType, recordID: recordID)
		if let feedExternalID = article.feed?.externalID {
			record[CloudKitArticleStatus.Fields.feedExternalID] = feedExternalID
		}
		record[CloudKitArticleStatus.Fields.read] = article.status.read ? "1" : "0"
		record[CloudKitArticleStatus.Fields.starred] = article.status.starred ? "1" : "0"
		return record
	}

	@MainActor func makeStatusRecord(_ statusUpdate: CloudKitArticleStatusUpdate) -> CKRecord {
		let recordID = CKRecord.ID(recordName: statusID(statusUpdate.articleID), zoneID: zoneID)
		let record = CKRecord(recordType: CloudKitArticleStatus.recordType, recordID: recordID)

		if let feedExternalID = statusUpdate.article?.feed?.externalID {
			record[CloudKitArticleStatus.Fields.feedExternalID] = feedExternalID
		}

		record[CloudKitArticleStatus.Fields.read] = statusUpdate.isRead ? "1" : "0"
		record[CloudKitArticleStatus.Fields.starred] = statusUpdate.isStarred ? "1" : "0"

		return record
	}

	func handleModifyArticlesError(_ error: Error, statusUpdates: [CloudKitArticleStatusUpdate]) async throws {
		if case CloudKitZoneError.userDeletedZone = error {
			try await createZoneRecord()
			try await modifyArticles(statusUpdates)
		} else {
			throw error
		}
	}
}
