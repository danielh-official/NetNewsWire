//
//  CloudKitArticleContentZone.swift
//  Account
//
//  Created by Brent Simmons on 4/14/26.
//  Copyright © 2026 Ranchero Software, LLC. All rights reserved.
//

import Foundation
import os
import RSParser
import CloudKit
import Articles
import SyncDatabase
import CloudKitSync

final class CloudKitArticleContentZone: CloudKitZone {

	private static let logger = cloudKitLogger
	static let cleanUpLimit = 400
	private static let jsonEncoder = JSONEncoder()
	private static let matchAllPredicate = NSPredicate(format: "creationDate >= %@", Date.distantPast as CVarArg)

	struct CloudKitArticle: Sendable {
		static let recordType = "Article"
		struct Fields {
			static let articleStatus = "articleStatus"
			static let feedURL = "webFeedURL"
			static let uniqueID = "uniqueID"
			static let title = "title"
			static let contentHTML = "contentHTML"
			static let contentHTMLData = "contentHTMLData"
			static let contentText = "contentText"
			static let contentTextData = "contentTextData"
			static let url = "url"
			static let externalURL = "externalURL"
			static let summary = "summary"
			static let imageURL = "imageURL"
			static let datePublished = "datePublished"
			static let dateModified = "dateModified"
			static let parsedAuthors = "parsedAuthors"
		}
	}

	struct ArticleRecordScanResult {
		let total: Int
		let starred: Int
		let unread: Int
		let read: Int
		let orphaned: Int
		let contentRecordIDByStatusID: [CKRecord.ID: CKRecord.ID]
		let orphanedContentRecordIDs: [CKRecord.ID]
	}

	struct ScanCache {
		private static let maxAge: TimeInterval = 5 * 60

		let creationDate: Date
		let contentRecordIDByStatusID: [CKRecord.ID: CKRecord.ID]
		let orphanedContentRecordIDs: [CKRecord.ID]

		var isValid: Bool {
			Date().timeIntervalSince(creationDate) < Self.maxAge
		}
	}

	var zoneID: CKRecordZone.ID
	weak var container: CKContainer?
	weak var database: CKDatabase?
	var delegate: CloudKitZoneDelegate?

	/// Zone ID for ArticleStatus records — used to reconstruct cross-zone record IDs during cleanup.
	private let statusZoneID: CKRecordZone.ID

	var scanCache: ScanCache?

	let syncArticleContentForUnreadArticles: @Sendable () -> Bool

	init(container: CKContainer, syncArticleContentForUnreadArticles: @escaping @Sendable () -> Bool) {
		self.container = container
		self.database = container.privateCloudDatabase
		self.zoneID = CKRecordZone.ID(zoneName: "ArticleContent", ownerName: CKCurrentUserDefaultName)
		self.statusZoneID = CKRecordZone.ID(zoneName: "Articles", ownerName: CKCurrentUserDefaultName)
		self.syncArticleContentForUnreadArticles = syncArticleContentForUnreadArticles
	}

	@MainActor func refreshArticleContent() async throws {
		do {
			try await fetchChangesInZone()
		} catch {
			if case CloudKitZoneError.userDeletedZone = error {
				try await createZoneRecord()
				try await refreshArticleContent()
			} else {
				throw error
			}
		}
	}

	@MainActor func modifyArticleContent(_ statusUpdates: [CloudKitArticleStatusUpdate]) async throws {
		guard !statusUpdates.isEmpty else {
			return
		}

		var modifyRecords = [CKRecord]()
		var newRecords = [CKRecord]()
		var deleteRecordIDs = [CKRecord.ID]()

		let syncUnreadContent = syncArticleContentForUnreadArticles()
		Self.logger.info("CloudKitArticleContentZone: modifyArticleContent syncUnreadContent: \(syncUnreadContent, privacy: .public)")

		for statusUpdate in statusUpdates {
			switch statusUpdate.record {
			case .all:
				modifyRecords.append(makeArticleRecord(statusUpdate.article!))
			case .new:
				if statusUpdate.article!.status.starred || syncUnreadContent {
					newRecords.append(makeArticleRecord(statusUpdate.article!))
				} else {
					Self.logger.debug("CloudKitArticleContentZone: modifyArticleContent skipping content for unread article \(statusUpdate.articleID, privacy: .public)")
				}
			case .delete:
				deleteRecordIDs.append(CKRecord.ID(recordName: articleID(statusUpdate.articleID), zoneID: zoneID))
			case .statusOnly:
				deleteRecordIDs.append(CKRecord.ID(recordName: articleID(statusUpdate.articleID), zoneID: zoneID))
			}
		}

		await Task.detached(priority: .userInitiated) {
			self.compressArticleRecords(modifyRecords)
			self.compressArticleRecords(newRecords)
		}.value

		do {
			try await modify(recordsToSave: modifyRecords, recordIDsToDelete: deleteRecordIDs)
			try await saveIfNew(newRecords)
		} catch {
			try await handleModifyArticleContentError(error, statusUpdates: statusUpdates)
		}
	}

	func deleteArticleContent(feedURL: String) async throws {
		let predicate = NSPredicate(format: "webFeedURL = %@", feedURL)
		let ckQuery = CKQuery(recordType: CloudKitArticle.recordType, predicate: predicate)
		try await delete(ckQuery: ckQuery)
	}

	/// Periodic cleanup: scans content records incrementally, stopping when the limit is hit.
	func cleanUpContentRecords(statusByRecordID: [CKRecord.ID: CloudKitArticlesZone.StatusRecordInfo], syncUnreadContent: Bool, dryRun: Bool, limit: Int = CloudKitArticleContentZone.cleanUpLimit) async throws -> Int {
		guard let database else {
			return 0
		}

		Self.logger.info("CloudKitArticleContentZone: cleanUpContentRecords: performing incremental scan")
		let deleteRecordIDs = try await scanContentRecordsIncrementally(database: database, statusByRecordID: statusByRecordID, syncUnreadContent: syncUnreadContent, limit: limit)
		Self.logger.info("CloudKitArticleContentZone: cleanUpContentRecords: \(deleteRecordIDs.count, privacy: .public) content records to delete")

		return try await deleteCleanUpRecords(deleteRecordIDs, dryRun: dryRun)
	}

	/// Cache-aware cleanup with per-category progress reporting.
	func cleanUpRecordsUsingCache(statusByRecordID: [CKRecord.ID: CloudKitArticlesZone.StatusRecordInfo], syncUnreadContent: Bool, dryRun: Bool, deleteStaleRecords: Bool, progress: @escaping @MainActor @Sendable (CloudKitCleanUpProgress) -> Void) async throws {
		guard database != nil else {
			return
		}

		let contentRecordIDByStatusID: [CKRecord.ID: CKRecord.ID]
		let orphanedContentRecordIDs: [CKRecord.ID]

		if let cache = scanCache, cache.isValid {
			Self.logger.info("CloudKitArticleContentZone: cleanUpRecordsUsingCache: using cached scan data")
			contentRecordIDByStatusID = cache.contentRecordIDByStatusID
			orphanedContentRecordIDs = cache.orphanedContentRecordIDs
		} else {
			Self.logger.info("CloudKitArticleContentZone: cleanUpRecordsUsingCache: no valid cache, performing full scan")
			let mappings = try await fetchAllContentRecordMappings()
			contentRecordIDByStatusID = mappings.contentRecordIDByStatusID
			orphanedContentRecordIDs = mappings.orphanedContentRecordIDs
		}
		scanCache = nil

		var categorized = categorizeContentRecordIDs(contentRecordIDByStatusID: contentRecordIDByStatusID, orphanedContentRecordIDs: orphanedContentRecordIDs, statusByRecordID: statusByRecordID, syncUnreadContent: syncUnreadContent)

		// TODO: remove dry run test data before shipping
		if dryRun {
			let fakeID = { CKRecord.ID(recordName: UUID().uuidString, zoneID: self.zoneID) }
			categorized = CategorizedContentRecordIDs(
				readContentIDs: (0..<8170).map { _ in fakeID() },
				unreadContentIDs: (0..<450).map { _ in fakeID() }
			)
		}

		var readContentDeleted = 0
		var unreadContentDeleted = 0

		func reportProgress(_ phase: CloudKitCleanUpPhase) {
			progress(CloudKitCleanUpProgress(phase: phase, staleStatusDeleted: 0, readContentDeleted: readContentDeleted, unreadContentDeleted: unreadContentDeleted))
		}

		if !categorized.readContentIDs.isEmpty {
			reportProgress(.deletingReadContent)
			Self.logger.info("CloudKitArticleContentZone: cleanUpRecordsUsingCache: \(dryRun ? "DRY RUN" : "deleting", privacy: .public) \(categorized.readContentIDs.count, privacy: .public) read content records")
			for batch in categorized.readContentIDs.chunked(into: Self.cleanUpLimit) {
				if dryRun {
					try await Task.sleep(for: .seconds(1))
				} else {
					try await delete(recordIDs: batch)
				}
				readContentDeleted += batch.count
				reportProgress(.deletingReadContent)
			}
		}

		if !categorized.unreadContentIDs.isEmpty {
			reportProgress(.deletingUnreadContent)
			Self.logger.info("CloudKitArticleContentZone: cleanUpRecordsUsingCache: \(dryRun ? "DRY RUN" : "deleting", privacy: .public) \(categorized.unreadContentIDs.count, privacy: .public) unread content records")
			for batch in categorized.unreadContentIDs.chunked(into: Self.cleanUpLimit) {
				if dryRun {
					try await Task.sleep(for: .seconds(1))
				} else {
					try await delete(recordIDs: batch)
				}
				unreadContentDeleted += batch.count
				reportProgress(.deletingUnreadContent)
			}
		}

		reportProgress(.completed)
		Self.logger.info("CloudKitArticleContentZone: cleanUpRecordsUsingCache: completed — read: \(readContentDeleted, privacy: .public), unread: \(unreadContentDeleted, privacy: .public)")
	}

	func scanArticleContentRecords(statusByRecordID: [CKRecord.ID: CloudKitArticlesZone.StatusRecordInfo], progress: @escaping @MainActor @Sendable (ArticleRecordScanResult) async -> Void) async throws -> ArticleRecordScanResult {
		guard database != nil else {
			return ArticleRecordScanResult(total: 0, starred: 0, unread: 0, read: 0, orphaned: 0, contentRecordIDByStatusID: [:], orphanedContentRecordIDs: [])
		}

		Self.logger.info("CloudKitArticleContentZone: scanArticleContentRecords: querying all Article records")
		let predicate = Self.matchAllPredicate
		let ckQuery = CKQuery(recordType: CloudKitArticle.recordType, predicate: predicate)

		var totalCount = 0
		var starredCount = 0
		var unreadCount = 0
		var readCount = 0
		var orphanedCount = 0
		var contentRecordIDByStatusID = [CKRecord.ID: CKRecord.ID]()
		var orphanedContentRecordIDs = [CKRecord.ID]()

		try await queryPaginated(ckQuery, desiredKeys: [CloudKitArticle.Fields.articleStatus]) { pageRecords in
			try Task.checkCancellation()
			for record in pageRecords {
				guard let statusRecordName = record[CloudKitArticle.Fields.articleStatus] as? String else {
					orphanedCount += 1
					orphanedContentRecordIDs.append(record.recordID)
					continue
				}
				let statusRecordID = CKRecord.ID(recordName: statusRecordName, zoneID: self.statusZoneID)
				if let statusInfo = statusByRecordID[statusRecordID] {
					contentRecordIDByStatusID[statusRecordID] = record.recordID
					if statusInfo.starred {
						starredCount += 1
					} else if statusInfo.read {
						readCount += 1
					} else {
						unreadCount += 1
					}
				} else {
					orphanedCount += 1
					orphanedContentRecordIDs.append(record.recordID)
				}
			}
			totalCount += pageRecords.count
			await progress(ArticleRecordScanResult(total: totalCount, starred: starredCount, unread: unreadCount, read: readCount, orphaned: orphanedCount, contentRecordIDByStatusID: [:], orphanedContentRecordIDs: []))
		}

		Self.logger.info("CloudKitArticleContentZone: scanArticleContentRecords: final — total: \(totalCount, privacy: .public), starred: \(starredCount, privacy: .public), unread: \(unreadCount, privacy: .public), read: \(readCount, privacy: .public), orphaned: \(orphanedCount, privacy: .public)")
		return ArticleRecordScanResult(total: totalCount, starred: starredCount, unread: unreadCount, read: readCount, orphaned: orphanedCount, contentRecordIDByStatusID: contentRecordIDByStatusID, orphanedContentRecordIDs: orphanedContentRecordIDs)
	}
}

private extension CloudKitArticleContentZone {

	func shouldDeleteContentRecord(statusInfo: CloudKitArticlesZone.StatusRecordInfo?, syncUnreadContent: Bool) -> Bool {
		guard let statusInfo else {
			return true
		}
		if statusInfo.starred {
			return false
		}
		return statusInfo.read || !syncUnreadContent
	}

	struct CategorizedContentRecordIDs {
		let readContentIDs: [CKRecord.ID]
		let unreadContentIDs: [CKRecord.ID]
	}

	func categorizeContentRecordIDs(contentRecordIDByStatusID: [CKRecord.ID: CKRecord.ID], orphanedContentRecordIDs: [CKRecord.ID], statusByRecordID: [CKRecord.ID: CloudKitArticlesZone.StatusRecordInfo], syncUnreadContent: Bool) -> CategorizedContentRecordIDs {
		var readContentIDs = [CKRecord.ID]()
		var unreadContentIDs = [CKRecord.ID]()

		readContentIDs.append(contentsOf: orphanedContentRecordIDs)

		for (statusID, contentRecordID) in contentRecordIDByStatusID {
			let statusInfo = statusByRecordID[statusID]
			guard shouldDeleteContentRecord(statusInfo: statusInfo, syncUnreadContent: syncUnreadContent) else {
				continue
			}
			guard let statusInfo else {
				readContentIDs.append(contentRecordID)
				continue
			}
			if statusInfo.read {
				readContentIDs.append(contentRecordID)
			} else {
				unreadContentIDs.append(contentRecordID)
			}
		}

		return CategorizedContentRecordIDs(readContentIDs: readContentIDs, unreadContentIDs: unreadContentIDs)
	}

	func fetchAllContentRecordMappings() async throws -> (contentRecordIDByStatusID: [CKRecord.ID: CKRecord.ID], orphanedContentRecordIDs: [CKRecord.ID]) {
		Self.logger.info("CloudKitArticleContentZone: fetchAllContentRecordMappings: querying all Article records")
		let predicate = Self.matchAllPredicate
		let ckQuery = CKQuery(recordType: CloudKitArticle.recordType, predicate: predicate)
		let records = try await query(ckQuery, desiredKeys: [CloudKitArticle.Fields.articleStatus])
		Self.logger.info("CloudKitArticleContentZone: fetchAllContentRecordMappings: fetched \(records.count, privacy: .public) records")

		var contentRecordIDByStatusID = [CKRecord.ID: CKRecord.ID]()
		var orphanedContentRecordIDs = [CKRecord.ID]()
		for record in records {
			guard let statusRecordName = record[CloudKitArticle.Fields.articleStatus] as? String else {
				orphanedContentRecordIDs.append(record.recordID)
				continue
			}
			let statusRecordID = CKRecord.ID(recordName: statusRecordName, zoneID: statusZoneID)
			contentRecordIDByStatusID[statusRecordID] = record.recordID
		}
		return (contentRecordIDByStatusID, orphanedContentRecordIDs)
	}

	func scanContentRecordsIncrementally(database: CKDatabase, statusByRecordID: [CKRecord.ID: CloudKitArticlesZone.StatusRecordInfo], syncUnreadContent: Bool, limit: Int) async throws -> [CKRecord.ID] {
		Self.logger.info("CloudKitArticleContentZone: scanContentRecordsIncrementally: querying Article records")
		let predicate = Self.matchAllPredicate
		let ckQuery = CKQuery(recordType: CloudKitArticle.recordType, predicate: predicate)

		var deleteRecordIDs = [CKRecord.ID]()

		var (matchResults, cursor) = try await database.records(
			matching: ckQuery, inZoneWith: zoneID,
			desiredKeys: [CloudKitArticle.Fields.articleStatus], resultsLimit: CKQueryOperation.maximumResults
		)
		processMatchResults(matchResults, statusByRecordID: statusByRecordID, syncUnreadContent: syncUnreadContent, limit: limit, into: &deleteRecordIDs)

		while let nextCursor = cursor, deleteRecordIDs.count < limit {
			(matchResults, cursor) = try await database.records(
				continuingMatchFrom: nextCursor,
				desiredKeys: [CloudKitArticle.Fields.articleStatus], resultsLimit: CKQueryOperation.maximumResults
			)
			processMatchResults(matchResults, statusByRecordID: statusByRecordID, syncUnreadContent: syncUnreadContent, limit: limit, into: &deleteRecordIDs)
		}

		Self.logger.info("CloudKitArticleContentZone: scanContentRecordsIncrementally: found \(deleteRecordIDs.count, privacy: .public) records to delete")
		return deleteRecordIDs
	}

	func processMatchResults(_ matchResults: [(CKRecord.ID, Result<CKRecord, Error>)], statusByRecordID: [CKRecord.ID: CloudKitArticlesZone.StatusRecordInfo], syncUnreadContent: Bool, limit: Int, into deleteRecordIDs: inout [CKRecord.ID]) {
		for (_, result) in matchResults {
			if deleteRecordIDs.count >= limit {
				break
			}
			guard case .success(let record) = result else {
				continue
			}
			let statusRecordName = record[CloudKitArticle.Fields.articleStatus] as? String
			let statusRecordID = statusRecordName.map { CKRecord.ID(recordName: $0, zoneID: statusZoneID) }
			let statusInfo = statusRecordID.flatMap { statusByRecordID[$0] }
			if shouldDeleteContentRecord(statusInfo: statusInfo, syncUnreadContent: syncUnreadContent) {
				deleteRecordIDs.append(record.recordID)
			}
		}
	}

	func deleteCleanUpRecords(_ deleteRecordIDs: [CKRecord.ID], dryRun: Bool) async throws -> Int {
		if deleteRecordIDs.isEmpty {
			Self.logger.info("CloudKitArticleContentZone: cleanUpContentRecords: nothing to clean up")
			return 0
		}

		if dryRun {
			Self.logger.info("CloudKitArticleContentZone: cleanUpContentRecords: DRY RUN — would delete \(deleteRecordIDs.count, privacy: .public) records")
			return deleteRecordIDs.count
		}

		Self.logger.info("CloudKitArticleContentZone: cleanUpContentRecords: deleting \(deleteRecordIDs.count, privacy: .public) records")
		for batch in deleteRecordIDs.chunked(into: Self.cleanUpLimit) {
			try await delete(recordIDs: batch)
		}
		Self.logger.info("CloudKitArticleContentZone: cleanUpContentRecords: deleted \(deleteRecordIDs.count, privacy: .public) records")
		return deleteRecordIDs.count
	}

	@MainActor func makeArticleRecord(_ article: Article) -> CKRecord {
		let recordID = CKRecord.ID(recordName: articleID(article.articleID), zoneID: zoneID)
		let record = CKRecord(recordType: CloudKitArticle.recordType, recordID: recordID)

		// Store the status record name as a plain String — CKRecord.Reference cannot span zones.
		record[CloudKitArticle.Fields.articleStatus] = statusID(article.articleID)
		record[CloudKitArticle.Fields.feedURL] = article.feed?.url
		record[CloudKitArticle.Fields.uniqueID] = article.uniqueID
		record[CloudKitArticle.Fields.title] = article.title
		record[CloudKitArticle.Fields.contentHTML] = article.contentHTML
		record[CloudKitArticle.Fields.contentText] = article.contentText
		record[CloudKitArticle.Fields.url] = article.rawLink
		record[CloudKitArticle.Fields.externalURL] = article.rawExternalLink
		record[CloudKitArticle.Fields.summary] = article.summary
		record[CloudKitArticle.Fields.imageURL] = article.rawImageLink
		record[CloudKitArticle.Fields.datePublished] = article.datePublished
		record[CloudKitArticle.Fields.dateModified] = article.dateModified

		if let authors = article.authors, !authors.isEmpty {
			var parsedAuthors = [String]()
			for author in authors {
				let parsedAuthor = ParsedAuthor(name: author.name,
												url: author.url,
												avatarURL: author.avatarURL,
												emailAddress: author.emailAddress)
				if let data = try? Self.jsonEncoder.encode(parsedAuthor), let encodedParsedAuthor = String(data: data, encoding: .utf8) {
					parsedAuthors.append(encodedParsedAuthor)
				}
			}
			record[CloudKitArticle.Fields.parsedAuthors] = parsedAuthors
		}

		return record
	}

	nonisolated func compressArticleRecords(_ records: [CKRecord]) {
		for record in records {
			if record.recordType == CloudKitArticle.recordType {
				if let contentHTML = record[CloudKitArticle.Fields.contentHTML] as? String {
					let data = Data(contentHTML.utf8) as NSData
					if let compressedData = try? data.compressed(using: .lzfse) {
						record[CloudKitArticle.Fields.contentHTMLData] = compressedData as Data
						record[CloudKitArticle.Fields.contentHTML] = nil
					}
				}
				if let contentText = record[CloudKitArticle.Fields.contentText] as? String {
					let data = Data(contentText.utf8) as NSData
					if let compressedData = try? data.compressed(using: .lzfse) {
						record[CloudKitArticle.Fields.contentTextData] = compressedData as Data
						record[CloudKitArticle.Fields.contentText] = nil
					}
				}
			}
		}
	}

	func articleID(_ id: String) -> String {
		"a|\(id)"
	}

	func statusID(_ id: String) -> String {
		"s|\(id)"
	}

	func handleModifyArticleContentError(_ error: Error, statusUpdates: [CloudKitArticleStatusUpdate]) async throws {
		if case CloudKitZoneError.userDeletedZone = error {
			try await createZoneRecord()
			try await modifyArticleContent(statusUpdates)
		} else {
			throw error
		}
	}
}
