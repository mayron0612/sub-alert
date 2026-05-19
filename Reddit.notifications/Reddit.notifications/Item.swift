//
//  Models.swift
//  Reddit.notifications
//

import Foundation
import SwiftData

@Model
final class Subreddit {
    var name: String
    var keywords: [String]
    var excludeKeywords: [String] = []
    var isActive: Bool
    var createdAt: Date
    /// How often the NAS polls this subreddit, in seconds.
    var refreshInterval: Int = 60

    init(name: String, keywords: [String] = [], excludeKeywords: [String] = [], isActive: Bool = true, refreshInterval: Int = 60) {
        self.name = name
        self.keywords = keywords
        self.excludeKeywords = excludeKeywords
        self.isActive = isActive
        self.createdAt = Date()
        self.refreshInterval = refreshInterval
    }
}

@Model
final class MatchedPost {
    var postID: String
    var subreddit: String
    var title: String
    var author: String
    var url: String
    var matchedKeyword: String
    var receivedAt: Date
    var isRead: Bool

    init(postID: String, subreddit: String, title: String, author: String, url: String, matchedKeyword: String, receivedAt: Date = Date()) {
        self.postID = postID
        self.subreddit = subreddit
        self.title = title
        self.author = author
        self.url = url
        self.matchedKeyword = matchedKeyword
        self.receivedAt = receivedAt
        self.isRead = false
    }
}
