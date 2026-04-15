//
//  CloudKitArticleContentZoneDelegate.swift
//  Account
//
//  Created by Brent Simmons on 4/14/26.
//  Copyright © 2026 Ranchero Software, LLC. All rights reserved.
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

final class CloudKitArticleContentZoneDelegate: CloudKitZoneDelegate {

	private static let logger = cloudKitLogger

	weak var account: Account?
	let syncErrorHandler: CloudKitSyncErrorHandler?

	init(account: Account, syncErrorHandler: CloudKitSyncErrorHandler?) {
		self.account = account
		self.syncErrorHandler = syncErrorHandler
	}

	func cloudKitDidModify(changed: [CKRecord], deleted: [CloudKitRecordKey]) async throws {
		// Deletions of Article content records don't require local action — article removal
		// is driven by ArticleStatus deletions in the Articles zone.
		guard !changed.isEmpty else {
			return
		}

		do {
			let feedIDsAndItems = await Task.detached(priority: .userInitiated) {
				let parsedItems = changed.compactMap { makeArticleContentParsedItem($0) }
				return Dictionary(grouping: parsedItems, by: { $0.feedURL }).mapValues { Set($0) }
			}.value

			var updateError: Error?

			for (feedID, parsedItems) in feedIDsAndItems {
				do {
					guard let articleChanges = try await self.account?.updateAsync(feedID: feedID, parsedItems: parsedItems, deleteOlder: false) else {
						continue
					}
					guard let deletes = articleChanges.deleted, !deletes.isEmpty else {
						continue
					}
					// Article removals are unexpected here (content zone doesn't drive deletes),
					// but handle them defensively.
					Self.logger.debug("CloudKitArticleContentZoneDelegate: unexpected article deletes for feedID \(feedID, privacy: .public)")
				} catch {
					updateError = error
					Self.logger.error("CloudKit: Error while storing article content: \(error.localizedDescription)")
				}
			}

			if let updateError {
				throw updateError
			}
		} catch {
			Self.logger.error("CloudKit: Error processing article content records: \(error.localizedDescription)")
			syncErrorHandler?(error, "Processing article content updates", #fileID, #function, #line)
			throw CloudKitZoneError.unknown
		}
	}
}

nonisolated func makeArticleContentParsedItem(_ articleRecord: CKRecord) -> ParsedItem? {
	guard articleRecord.recordType == CloudKitArticleContentZone.CloudKitArticle.recordType else {
		return nil
	}

	var parsedAuthors = Set<ParsedAuthor>()
	let decoder = JSONDecoder()

	if let encodedParsedAuthors = articleRecord[CloudKitArticleContentZone.CloudKitArticle.Fields.parsedAuthors] as? [String] {
		for encodedParsedAuthor in encodedParsedAuthors {
			if let data = encodedParsedAuthor.data(using: .utf8), let parsedAuthor = try? decoder.decode(ParsedAuthor.self, from: data) {
				parsedAuthors.insert(parsedAuthor)
			}
		}
	}

	guard let uniqueID = articleRecord[CloudKitArticleContentZone.CloudKitArticle.Fields.uniqueID] as? String,
		  let feedURL = articleRecord[CloudKitArticleContentZone.CloudKitArticle.Fields.feedURL] as? String else {
		return nil
	}

	var contentHTML = articleRecord[CloudKitArticleContentZone.CloudKitArticle.Fields.contentHTML] as? String
	if let contentHTMLData = articleRecord[CloudKitArticleContentZone.CloudKitArticle.Fields.contentHTMLData] as? NSData {
		if let decompressedContentHTMLData = try? contentHTMLData.decompressed(using: .lzfse) {
			contentHTML = String(data: decompressedContentHTMLData as Data, encoding: .utf8)
		}
	}

	var contentText = articleRecord[CloudKitArticleContentZone.CloudKitArticle.Fields.contentText] as? String
	if let contentTextData = articleRecord[CloudKitArticleContentZone.CloudKitArticle.Fields.contentTextData] as? NSData {
		if let decompressedContentTextData = try? contentTextData.decompressed(using: .lzfse) {
			contentText = String(data: decompressedContentTextData as Data, encoding: .utf8)
		}
	}

	return ParsedItem(syncServiceID: nil,
					  uniqueID: uniqueID,
					  feedURL: feedURL,
					  url: articleRecord[CloudKitArticleContentZone.CloudKitArticle.Fields.url] as? String,
					  externalURL: articleRecord[CloudKitArticleContentZone.CloudKitArticle.Fields.externalURL] as? String,
					  title: articleRecord[CloudKitArticleContentZone.CloudKitArticle.Fields.title] as? String,
					  language: nil,
					  contentHTML: contentHTML,
					  contentText: contentText,
					  markdown: nil,
					  summary: articleRecord[CloudKitArticleContentZone.CloudKitArticle.Fields.summary] as? String,
					  imageURL: articleRecord[CloudKitArticleContentZone.CloudKitArticle.Fields.imageURL] as? String,
					  bannerImageURL: articleRecord[CloudKitArticleContentZone.CloudKitArticle.Fields.imageURL] as? String,
					  datePublished: articleRecord[CloudKitArticleContentZone.CloudKitArticle.Fields.datePublished] as? Date,
					  dateModified: articleRecord[CloudKitArticleContentZone.CloudKitArticle.Fields.dateModified] as? Date,
					  authors: parsedAuthors,
					  tags: nil,
					  attachments: nil)
}
