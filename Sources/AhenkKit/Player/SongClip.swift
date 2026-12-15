import Foundation

/// The song's own clip, in step with the song: when a song plays as sound
/// (Spotify, Apple Music, a song on YouTube Music, …) the live wallpaper
/// shows the official video YouTube files for it, silent, at the song's
/// place in it.
///
/// A clip is its own recording of the song: often the album's, later (an
/// intro) or with a scene in between. Where the song falls in it is its
/// map (`SongClipMap`), found the fastest way there is and kept
/// (`SongClipMaps`):
/// YouTube Music can provide a segment map. While that loads, the
/// player can compare buffered sound or match words to timed lyrics.
/// Until a map is available, the clip follows the song's own clock.
public enum SongClip {
    /// A clip is looked for: music that plays as sound, with a title and an
    /// artist to ask by. A music video in the browser is its own picture
    /// already (`YouTubeSongs.clipPictureURLs`); the demo asks nobody.
    public static func isWanted(for snapshot: NowPlayingSnapshot) -> Bool {
        let track = snapshot.track
        guard track.source != .demo, !snapshot.isMusicVideo, AudioCapturePolicy.reactsTo(snapshot) else { return false }
        return !track.title.trimmingCharacters(in: .whitespaces).isEmpty && !track.artist.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// A song's clip and what its length says about it.
    public struct Found: Equatable, Sendable {
        public var video: YouTubeVideo
        /// About as long as the song: most likely the same recording from
        /// the same start, so it may play before its offset is heard.
        public var isAsLongAsTheSong: Bool
    }

    /// What YouTube files for the song, as the clip to play: its official
    /// video. `nil`: the song has none (only its recording over the cover,
    /// or somebody's upload), or one of a length nobody knows.
    public static func clip(from entry: YouTubeMusicEntry?, songDuration: TimeInterval) -> Found? {
        guard let entry, entry.kind == .officialVideo, let length = entry.duration, length > 0 else { return nil }
        let fits = VideoSync.mode(isSongVideo: true, syncEnabled: true, songDuration: songDuration, videoDuration: length) == .followsSong
        return Found(video: entry.video, isAsLongAsTheSong: fits)
    }

    /// Length alone cannot distinguish an intro from credits or a scene.
    /// Keep the song clock until we have evidence, so the initial audio
    /// buffer also covers the start of the recording.
    public static func guess(songDuration: TimeInterval, videoDuration: TimeInterval?) -> SongClipMap? {
        guard songDuration > 0, let videoDuration, videoDuration > 0 else { return nil }
        return SongClipMap(offset: 0)
    }

    /// The offsets that are possible at all: the song lies inside its clip
    /// (give or take a few seconds of silence cut from either), so it
    /// starts no earlier than the clip and no later than the clip is
    /// longer. `nil` when a length is not known.
    public static func possibleOffsets(songDuration: TimeInterval, videoDuration: TimeInterval?) -> ClosedRange<TimeInterval>? {
        guard songDuration > 0, let videoDuration, videoDuration > 0 else { return nil }
        return -4...(max(0, videoDuration - songDuration) + 4)
    }

    /// The same title can identify different masters, even at the same length.
    public static func recordingID(_ track: Track) -> String? {
        guard track.source == .youtubeMusic || track.source == .youtube else { return nil }
        return BrowserSite.youtubeVideoID(track.id)
    }

    /// How much of the two can be the same recording at all, when both
    /// lengths are known: neither much longer than the other (a 199 s song
    /// is no 5 min remix), and no longer than either of them.
    public static func possibleLengths(songDuration: TimeInterval, videoDuration: TimeInterval?) -> ClosedRange<TimeInterval>? {
        guard songDuration > 0, let videoDuration, videoDuration > 0 else { return nil }
        let slack = max(15, 0.25 * min(songDuration, videoDuration))
        let high = min(min(songDuration, videoDuration), songDuration + slack)
        let low = max(0.5 * songDuration, songDuration - slack)
        guard low <= high else { return nil }
        return low...high
    }

    /// An offset this small is the song's own start: the words are heard
    /// to about half a second, so less than this is not told apart.
    public static let smallestOffset: TimeInterval = 0.75

    /// The offset a heard shift stands for: a small one is none.
    public static func offset(from shift: LyricShift) -> TimeInterval {
        abs(shift.seconds) < smallestOffset ? 0 : shift.seconds
    }

    /// A clip that is only heard (the live check) is asked for at no more than 480p.
    public static let hearingPlan = WallpaperPowerPlan(quality: .full, reason: .normal, maximumVideoSide: 854, peakBitRate: 0, animationFrameRate: 30)

    /// One song, for telling a new song from news about the same one.
    public static func songKey(_ snapshot: NowPlayingSnapshot) -> String {
        let track = snapshot.track
        return "\(track.source.rawValue)|\(track.id)|\(TrackMatching.normalized(track.title))|\(TrackMatching.normalized(track.artist))"
    }
}

/// Where a song falls in its clip: the stretches the two share, in the
/// clip's order. Most clips are one stretch (the album's recording after
/// an intro); a clip with a scene in the middle is two.
public struct SongClipMap: Codable, Equatable, Sendable {
    public struct Segment: Codable, Equatable, Sendable {
        public var video: TimeInterval
        public var song: TimeInterval
        public var duration: TimeInterval

        public init(video: TimeInterval, song: TimeInterval, duration: TimeInterval) {
            self.video = video
            self.song = song
            self.duration = duration
        }
    }

    public var segments: [Segment]

    /// The song runs through the clip from `offset` seconds into it.
    /// `sharedSeconds` is how much of the two actually overlaps (as far as
    /// the clip's or the song's end, whichever comes first); the clip's
    /// last frame is held after it instead of playing its own outro. `nil`
    /// (or no sensible value) is taken as unknown, and the clip runs on.
    public init(offset: TimeInterval, sharedSeconds: TimeInterval? = nil) {
        let known = sharedSeconds.flatMap { $0.isFinite && $0 > 0 && $0 < Self.unknownSharedSeconds ? $0 : nil }
        segments = [Segment(video: max(0, offset), song: max(0, -offset), duration: known ?? Self.unknownSharedSeconds)]
    }

    /// How long a stretch of a map is taken to be when its end is unknown.
    static let unknownSharedSeconds: TimeInterval = 86_400

    /// The stretches a site pairs; `nil` when none is usable.
    public init?(segments: [Segment]) {
        let usable = segments
            .filter { [$0.video, $0.song, $0.duration].allSatisfy(\.isFinite) && $0.video >= 0 && $0.song >= 0 && $0.duration > 0 }
            .sorted { $0.song < $1.song }
        guard !usable.isEmpty else { return nil }
        self.segments = usable
    }

    /// What YouTube Music says about a clip, when it is about the song
    /// that plays: a song of another length is another recording (a live
    /// take, another edit), whose stretches say nothing about this one.
    public init?(_ clip: BridgeClip, songDuration: TimeInterval) {
        if songDuration > 0, let length = clip.songSeconds, abs(length - songDuration) > max(3, songDuration * 0.02) { return nil }
        self.init(segments: clip.segments.map { Segment(video: $0.video, song: $0.song, duration: $0.duration) })
    }

    /// Audio correlation measures fractions of a second. The noise floor
    /// for recognized words must never erase those offsets.
    public init(audio match: AudioClipMatch, songDuration: TimeInterval, videoDuration: TimeInterval?) {
        let songLeft = songDuration > 0 ? songDuration + min(0, match.offset) : nil
        let videoLeft = videoDuration.flatMap { $0 > 0 ? $0 - max(0, match.offset) : nil }
        self.init(offset: match.offset, sharedSeconds: [songLeft, videoLeft].compactMap { $0 }.min())
    }

    /// Where the clip is when the song is at `song`: inside a shared
    /// stretch, the same moment of it; before the first one, as far before
    /// it in the clip (never before the clip's start); between two or
    /// after the last, the clip runs on from the stretch before.
    public func videoPosition(song: TimeInterval) -> TimeInterval {
        guard let first = segments.first else { return max(0, song) }
        let segment = segments.last { $0.song <= song } ?? first
        let position = max(0, segment.video + (song - segment.song))
        // Past the last shared stretch the clip's own outro is not the
        // song: hold its last shared frame.
        if let last = segments.last, song >= last.song + last.duration {
            return min(position, last.video + last.duration)
        }
        return position
    }

    /// Where the last shared stretch ends in the song, when it is known.
    public var sharedEndSong: TimeInterval? {
        guard let last = segments.last, last.duration < Self.unknownSharedSeconds else { return nil }
        return last.song + last.duration
    }

    /// The offset of a clip that is one stretch (for the log).
    public var offset: TimeInterval? {
        segments.count == 1 ? segments[0].video - segments[0].song : nil
    }
}

/// Where songs fall in their clips, kept between runs (the catalog cache):
/// a map once known is not asked for or heard again, and a clip whose map
/// could not be told is not tried again for a few days.
public struct SongClipMaps: Sendable {
    /// What is known about one song and clip.
    public enum Known: Equatable, Sendable {
        case map(SongClipMap)
        /// Tried, and it could not be told.
        case unknown
    }

    private struct Stored: Codable {
        var map: SongClipMap?
    }

    static let lifetime: TimeInterval = 365 * 86_400
    static let unknownLifetime: TimeInterval = 3 * 86_400

    private let cache: CatalogCache
    private let clock: @Sendable () -> Date

    public init(cache: CatalogCache, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.cache = cache
        self.clock = clock
    }

    static func key(videoID: String, track: Track) -> String {
        // Earlier entries could be based on a lyric timestamp alone.
        let recording = SongClip.recordingID(track) ?? ""
        return "clip-map:v3:\(recording)|\(videoID)|\(TrackMatching.normalized(track.artist))|\(TrackMatching.coreTitle(track.title))|\(Int(track.duration.rounded()))"
    }

    public func known(videoID: String, track: Track) -> Known? {
        let key = Self.key(videoID: videoID, track: track)
        guard let stored = cache.value(Stored.self, forKey: key, maxAge: Self.lifetime, now: clock()) else { return nil }
        if let map = stored.map { return .map(map) }
        return cache.value(Stored.self, forKey: key, maxAge: Self.unknownLifetime, now: clock()) != nil ? .unknown : nil
    }

    public func remember(_ known: Known, videoID: String, track: Track) {
        var stored = Stored(map: nil)
        if case .map(let map) = known { stored.map = map }
        cache.store(stored, forKey: Self.key(videoID: videoID, track: track), onDisk: true, now: clock())
    }
}
