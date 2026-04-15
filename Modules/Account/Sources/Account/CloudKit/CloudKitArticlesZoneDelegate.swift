//
//  CloudKitArticlesZoneDelegate.swift
//  Account
//
//  Created by Maurice Parker on 4/1/20.
//  Copyright © 2020 Ranchero Software, LLC. All rights reserved.
//

import Foundation
import os
import RSCore
import RSParser
import RSWeb
import CloudKit
import SyncDatabase
import Articles
import ArticlesDatabase
import CloudKitSync

final class CloudKitArticlesZoneDelegate: CloudKitZoneDelegate {

	private static let logger = cloudKitLogger

	weak var account: Account?
	var syncDatabase: SyncDatabase
	let syncErrorHandler: CloudKitSyncErrorHandler?

	init(account: Account, database: SyncDatabase, syncErrorHandler: CloudKitSyncErrorHandler?) {
		self.account = account
		self.syncDatabase = database
		self.syncErrorHandler = syncErrorHandler
	}

	func cloudKitDidModify(changed: [CKRecord], deleted: [CloudKitRecordKey]) async throws {
		do {
			let pendingReadStatusArticleIDs = try await syncDatabase.selectPendingReadStatusArticleIDs() ?? Set<String>()
			let pendingStarredStatusArticleIDs = try await syncDatabase.selectPendingStarredStatusArticleIDs() ?? Set<String>()

			await delete(recordKeys: deleted, pendingStarredStatusArticleIDs: pendingStarredStatusArticleIDs)
			try await update(records: changed,
							 pendingReadStatusArticleIDs: pendingReadStatusArticleIDs,
							 pendingStarredStatusArticleIDs: pendingStarredStatusArticleIDs)
		} catch {
			Self.logger.error("CloudKit: Error getting sync status records: \(error.localizedDescription)")
			syncErrorHandler?(error, "Processing article status updates", #fileID, #function, #line)
			throw CloudKitZoneError.unknown
		}
	}
}

private extension CloudKitArticlesZoneDelegate {

	func delete(recordKeys: [CloudKitRecordKey], pendingStarredStatusArticleIDs: Set<String>) async {
		let receivedRecordIDs = recordKeys.filter({ $0.recordType == CloudKitArticlesZone.CloudKitArticleStatus.recordType }).map({ $0.recordID })
		let receivedArticleIDs = Set(receivedRecordIDs.map({ stripPrefix($0.externalID) }))
		let deletableArticleIDs = receivedArticleIDs.subtracting(pendingStarredStatusArticleIDs)

		guard !deletableArticleIDs.isEmpty else {
			return
		}

		try? await syncDatabase.deleteSelectedForProcessing(deletableArticleIDs)
		try? await account?.delete(articleIDs: deletableArticleIDs)
	}

	func update(records: [CKRecord], pendingReadStatusArticleIDs: Set<String>, pendingStarredStatusArticleIDs: Set<String>) async throws {

		let receivedUnreadArticleIDs = Set(records.filter({ $0[CloudKitArticlesZone.CloudKitArticleStatus.Fields.read] == "0" }).map({ stripPrefix($0.externalID) }))
		let receivedReadArticleIDs = Set(records.filter({ $0[CloudKitArticlesZone.CloudKitArticleStatus.Fields.read] == "1" }).map({ stripPrefix($0.externalID) }))
		let receivedUnstarredArticleIDs = Set(records.filter({ $0[CloudKitArticlesZone.CloudKitArticleStatus.Fields.starred] == "0" }).map({ stripPrefix($0.externalID) }))
		let receivedStarredArticleIDs = Set(records.filter({ $0[CloudKitArticlesZone.CloudKitArticleStatus.Fields.starred] == "1" }).map({ stripPrefix($0.externalID) }))

		let updateableUnreadArticleIDs = receivedUnreadArticleIDs.subtracting(pendingReadStatusArticleIDs)
		let updateableReadArticleIDs = receivedReadArticleIDs.subtracting(pendingReadStatusArticleIDs)
		let updateableUnstarredArticleIDs = receivedUnstarredArticleIDs.subtracting(pendingStarredStatusArticleIDs)
		let updateableStarredArticleIDs = receivedStarredArticleIDs.subtracting(pendingStarredStatusArticleIDs)

		nonisolated(unsafe) var updateError: Error?

		do {
			try await self.account?.markAsUnreadAsync(articleIDs: updateableUnreadArticleIDs)
		} catch {
			updateError = error
			Self.logger.error("CloudKit: Error while storing unread statuses: \(error.localizedDescription)")
		}

		do {
			try await self.account?.markAsReadAsync(articleIDs: updateableReadArticleIDs)
		} catch {
			updateError = error
			Self.logger.error("CloudKit: Error while storing read statuses: \(error.localizedDescription)")
		}

		do {
			try await self.account?.markAsUnstarredAsync(articleIDs: updateableUnstarredArticleIDs)
		} catch {
			updateError = error
			Self.logger.error("CloudKit: Error while storing unstarred statuses: \(error.localizedDescription)")
		}

		do {
			try await self.account?.markAsStarredAsync(articleIDs: updateableStarredArticleIDs)
		} catch {
			updateError = error
			Self.logger.error("CloudKit: Error while storing starred statuses: \(error.localizedDescription)")
		}

		if let updateError {
			throw updateError
		}
	}

	func stripPrefix(_ externalID: String) -> String {
		return String(externalID[externalID.index(externalID.startIndex, offsetBy: 2)..<externalID.endIndex])
	}
}
