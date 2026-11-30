import SwiftUI
import TVCore

/// The Telegram section: the posts of the channels the viewer added as subscriptions (a `t.me`
/// address in Settings › Subscriptions becomes a Telegram source), shown as one feed. Reading goes
/// through `TelegramSource` — the same pages the source browses, so the proxy entry kept with the
/// source and the share-link playback apply here too. A tap opens the source's own detail page, with
/// its episode lines, exactly as opening the post from the source does. Promo posts can be folded.
@MainActor @Observable final class TelegramFeedModel {
    /// One followed channel: the Telegram source of an enabled subscription, with its subscription.
    struct Source: Identifiable, Hashable {
        let site: Site
        let config: Subscription
        let channel: String
        var id: String { site.key }
        /// `@durov` — the chip and card captions.
        var handle: String { "@" + channel }
    }

    /// One post of one source in the feed.
    struct Card: Identifiable, Hashable {
        let post: TelegramSource.Post
        let source: Source
        var id: String { source.key + "/\(post.id)" }
    }

    private(set) var sources: [Source] = []
    /// nil = every channel merged; otherwise one source's key.
    var selected: String?
    private(set) var cards: [Card] = []
    private(set) var busy = false
    private(set) var loadingMore = false
    private(set) var error: String?
    /// source key → `before` cursor of the last page read; nil value = the channel's start is reached.
    private var cursors: [String: Int?] = [:]
    private let http = HTTPClient()

    /// Re-points the feed at the followed sources; a changed list starts a fresh read.
    func setSources(_ list: [Source]) {
        guard list.map(\.id) != sources.map(\.id) else { return }
        sources = list
        if let selected, !list.contains(where: { $0.id == selected }) { selected = nil }
        cards = []
        cursors = [:]
        error = nil
    }

    private var readingTargets: [Source] {
        selected != nil ? sources.filter { $0.id == selected } : sources
    }

    /// Re-reads the newest page of every followed channel.
    func refresh() async {
        guard !busy, !sources.isEmpty else { return }
        busy = true
        error = nil
        cards = []
        cursors = [:]
        for source in readingTargets { await load(source, older: false) }
        busy = false
    }

    /// Reads older pages of every channel that still has them.
    func loadMore() async {
        guard !loadingMore, !busy, hasMore else { return }
        loadingMore = true
        for source in readingTargets where (cursors[source.id] ?? nil) != nil {
            await load(source, older: true)
        }
        loadingMore = false
    }

    var hasMore: Bool { readingTargets.contains { (cursors[$0.id] ?? nil) != nil } }

    private func load(_ source: Source, older: Bool) async {
        let key = source.id
        let before = older ? (cursors[key] ?? nil) : nil
        if older, before == nil { return }   // already at the channel's start
        do {
            let page = try await TelegramSource.sectionPage(source.site, before: before, http: http)
            let seen = Set(cards.filter { $0.source.id == key }.map(\.post.id))
            cards += page.posts.filter { !seen.contains($0.id) }.map { Card(post: $0, source: source) }
            cursors[key] = page.oldest
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct TelegramView: View {
    @Environment(Store.self) private var app
    @State private var feed = TelegramFeedModel()
    @AppStorage("telegram.hidesPromos") private var hidesPromos = false

    /// The Telegram sources of the enabled subscriptions, with the subscription each came in on.
    private var sources: [TelegramFeedModel.Source] {
        app.subscriptions.filter(\.enabled).compactMap { entry in
            guard let config = app.documents[entry.address] else { return nil }
            return config.sites.filter(\.isTelegram).compactMap { site in
                TelegramSource.sourceChannel(site).map { TelegramFeedModel.Source(site: site, config: config, channel: $0) }
            }.first
        }
    }

    /// The feed of the selected channel, with promo posts folded, and how many were.
    private var visible: ([TelegramFeedModel.Card], Int) {
        var kept: [TelegramFeedModel.Card] = []
        var blocked = 0
        for card in feed.cards where feed.selected == nil || card.source.id == feed.selected {
            if TelegramFilter.hidden(card.post, channel: card.source.channel, hidingPromos: hidesPromos) { blocked += 1 }
            else { kept.append(card) }
        }
        return (kept, blocked)
    }

    var body: some View {
        Group {
            if sources.isEmpty {
                TelegramWelcome()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: Layout.sectionSpacing) {
                        TelegramChannelBar(feed: feed, hidesPromos: $hidesPromos)
                        if let error = feed.error {
                            EmptyResults(symbol: "wifi.exclamationmark", title: L10n.text("Telegram could not be reached"), message: error)
                        } else if visible.0.isEmpty {
                            if feed.busy {
                                ProgressView().frame(maxWidth: .infinity).padding(Layout.sectionSpacing)
                            } else {
                                EmptyResults(symbol: "paperplane", title: L10n.text("No videos yet"),
                                             message: L10n.text("The channels have no posts with videos, or their previews are off."))
                            }
                        } else {
                            TelegramFeedList(feed: feed, cards: visible.0)
                            if visible.1 > 0 {
                                Text(L10n.text("%lld promo post(s) hidden", visible.1))
                                    .font(.footnote).foregroundStyle(.secondary)
                                    .padding(.horizontal, Layout.gutter)
                            }
                        }
                    }
                    .padding(.vertical, Layout.gutter)
                    .frame(maxWidth: Layout.maxWidth).frame(maxWidth: .infinity)
                }
            }
        }
        .background { Backdrop() }
        .tabTitle(L10n.text("Telegram"))
        .task(id: sources.map(\.id).joined(separator: ",")) {
            feed.setSources(sources)
            if feed.cards.isEmpty, !feed.sources.isEmpty { await feed.refresh() }
        }
        .refreshable { await feed.refresh() }
    }
}

/// The channel switcher: All + one chip per followed source, and the promo filter.
private struct TelegramChannelBar: View {
    let feed: TelegramFeedModel
    @Binding var hidesPromos: Bool

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                chip(nil, label: L10n.text("All"))
                ForEach(feed.sources) { source in
                    chip(source.id, label: source.handle)
                }
                Button {
                    hidesPromos.toggle()
                } label: {
                    Label(L10n.text("Hide Promo Posts"), systemImage: hidesPromos ? "eye.slash.fill" : "eye.slash")
                        .labelStyle(.iconOnly).font(.footnote)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(hidesPromos ? Brand.accent.opacity(0.22) : Color.primary.opacity(0.06), in: Capsule())
                }
                .controlButton()
                .accessibilityLabel(L10n.text("Hide Promo Posts"))
            }
            .padding(.horizontal, Layout.gutter)
        }
    }

    private func chip(_ id: String?, label: String) -> some View {
        Button { feed.selected = id } label: {
            Text(label).font(.footnote.weight(feed.selected == id ? .bold : .regular)).lineLimit(1)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(feed.selected == id ? Brand.accent.opacity(0.22) : Color.primary.opacity(0.06),
                            in: Capsule())
        }
        .controlButton()
    }
}

private struct TelegramFeedList: View {
    let feed: TelegramFeedModel
    let cards: [TelegramFeedModel.Card]

    var body: some View {
        LazyVGrid(columns: Layout.cardColumns, spacing: Layout.gridRowSpacing) {
            ForEach(cards) { card in
                NavigationLink {
                    destination(card)
                } label: {
                    TelegramCard(card: card)
                }
                .cardButton()
            }
            if feed.hasMore {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .task { await feed.loadMore() }
            }
        }
        .padding(.horizontal, Layout.gutter)
    }

    /// The source's own detail page for the post: its episode lines, share-link groups included,
    /// exactly as opening the same post from the source does.
    private func destination(_ card: TelegramFeedModel.Card) -> some View {
        let client = CatalogClient(site: card.source.site, origin: card.source.config.origin,
                                   jarURL: card.source.config.spiderURL).applying(card.source.config)
        let video = Video(id: String(card.post.id),
                          name: card.post.title.isEmpty ? L10n.text("Post") : card.post.title,
                          poster: card.post.poster.flatMap { URL(string: $0) },
                          remarks: card.post.date)
        return CatalogDestination(video: video, client: client)
    }
}

private struct TelegramCard: View {
    let card: TelegramFeedModel.Card

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Color.clear.aspectRatio(16.0 / 9.0, contentMode: .fit)
                .overlay {
                    PosterImage(url: card.post.poster.flatMap { URL(string: $0) }, symbol: "paperplane")
                }
                .posterClip(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .coverOverlay(alignment: .bottomLeading) {
                    if card.post.video != nil {
                        Label(L10n.text("Video"), systemImage: "play.fill")
                            .font(.caption2.weight(.semibold)).labelStyle(.iconOnly)
                            .foregroundStyle(.white).padding(.horizontal, 8).padding(.vertical, 4)
                            .glassSurface(.regular.tint(.black.opacity(0.45)), in: Capsule()).padding(8)
                    }
                }
            Text(card.post.title.isEmpty ? L10n.text("Post") : card.post.title)
                .font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                .lineLimit(2).truncationMode(.tail).cardCaption()
            Text(card.source.handle + (card.post.date.isEmpty ? "" : " · " + card.post.date))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

/// No Telegram source added yet: how to follow a channel.
private struct TelegramWelcome: View {
    #if os(tvOS)
    private let icon: CGFloat = 132, titleSize: CGFloat = 46, text: CGFloat = 28, width: CGFloat = 960
    #else
    private let icon: CGFloat = 84, titleSize: CGFloat = 24, text: CGFloat = 15, width: CGFloat = 440
    #endif

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "paperplane.fill")
                .font(.system(size: icon * 0.42, weight: .bold)).foregroundStyle(Brand.accent)
                .frame(width: icon, height: icon).background(Brand.accent.opacity(0.14), in: Circle())
                .accessibilityHidden(true)
            Text(L10n.text("Read Telegram Channels")).font(.system(size: titleSize, weight: .bold))
            Text(L10n.text("Add a public Telegram channel under Subscriptions — its t.me address, like https://t.me/durov — and its posts appear here as a feed. Public channels with the web preview on only."))
                .font(.system(size: text)).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: width)
        }
        .padding(Layout.gutter)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .tvFocusSection()
    }
}
