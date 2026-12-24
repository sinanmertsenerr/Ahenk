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
        guard songDuration.isFinite, songDuration > 0, let videoDuration, videoDuration.isFinite, videoDuration > 0 else { return nil }
        let close = VideoSync.mode(
            isSongVideo: true, syncEnabled: true, songDuration: songDuration, videoDuration: videoDuration
        ) == .followsSong
        return SongClipMap(offset: 0, confidence: close ? .provisional : .pending)
    }

    /// Either recording may lose an intro and gain an outro, even when
    /// lengths agree. Search every offset with enough shared audio.
    public static func possibleOffsets(songDuration: TimeInterval, videoDuration: TimeInterval?) -> ClosedRange<TimeInterval>? {
        let minimum = AudioClipAligner.minimumOverlapSeconds
        guard songDuration.isFinite, songDuration >= minimum, let videoDuration, videoDuration.isFinite, videoDuration >= minimum else { return nil }
        return (minimum - songDuration)...(videoDuration - minimum)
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

    /// Only provider timestamps for this recording are alignment evidence.
    /// UI offsets (including manual nudges) belong to lyric presentation.
    public static func alignmentLines(
        _ lyrics: SyncedLyrics, query: LyricsQuery, authority: LyricsTimingAuthority, track: Track
    ) -> [LyricLine] {
        guard authority != .unverified, !TrackMatching.normalized(query.artist).isEmpty,
              !TrackMatching.editionTitle(query.title).isEmpty,
              WallpaperSongStore.songKey(title: query.title, artist: query.artist)
                == WallpaperSongStore.songKey(title: track.title, artist: track.artist)
        else { return [] }
        return lyrics.lines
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

    public enum Confidence: String, Codable, Sendable {
        /// Keep artwork up while aligning, subject to the caller's deadline.
        case pending
        /// A plausible starting position subject to a short pairing grace period.
        case provisional
        case verified
    }

    public private(set) var confidence: Confidence
    public var isVerified: Bool { confidence == .verified }
    public var needsDelayedReveal: Bool { !isVerified }
    public var segments: [Segment]

    /// Word matches can guide the hidden player but cannot verify a recording.
    public var provisional: Self {
        var copy = self
        copy.confidence = .provisional
        return copy
    }

    /// The song runs through the clip from `offset` seconds into it.
    /// `sharedSeconds` is how much of the two actually overlaps (as far as
    /// the clip's or the song's end, whichever comes first); the clip's
    /// last frame is held after it instead of playing its own outro. `nil`
    /// (or no sensible value) is taken as unknown, and the clip runs on.
    public init(offset: TimeInterval, sharedSeconds: TimeInterval? = nil, confidence: Confidence = .verified) {
        self.confidence = confidence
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
        for (a, b) in zip(usable, usable.dropFirst()) {
            guard a.song + a.duration <= b.song + 0.001, a.video + a.duration <= b.video + 0.001 else { return nil }
        }
        self.segments = usable
        confidence = .verified
    }

    /// What YouTube Music says about a clip, when it is about the song
    /// that plays: a song of another length is another recording (a live
    /// take, another edit), whose stretches say nothing about this one.
    public init?(_ clip: BridgeClip, songDuration: TimeInterval) {
        if let rawType = clip.songVideoType, SongVideoKind(youTubeType: rawType) != .artTrack { return nil }
        if let other = clip.songID, other == clip.videoID { return nil }
        if clip.direction == .counterpart, clip.songVideoType == nil, clip.songSeconds == nil { return nil }
        if songDuration > 0, let length = clip.songSeconds, abs(length - songDuration) > max(3, songDuration * 0.02) { return nil }
        self.init(segments: clip.segments.map { Segment(video: $0.video, song: $0.song, duration: $0.duration) })
    }

    /// Validates a YouTube Music bridge pairing against the requested wallpaper
    /// `videoID`, optional playing `songID`, durations, `BridgeClip.direction`
    /// (`.primary` vs `.counterpart`), and `BridgeClip.songVideoType`.
    ///
    /// Extension 1.7.6 normalizes segment clocks to `(video, song)` order even
    /// when `direction == .counterpart` (reversed wrapper where primary was the
    /// ATV song and counterpart was the requested OMV). If a caller passes an
    /// unnormalized reversed clip whose `videoID == songID` and `songID == videoID`,
    /// both axes and `songSeconds` are reversed and validated accordingly.
    public init?(
        _ clip: BridgeClip, songID: String?, videoID: String,
        songDuration: TimeInterval, videoDuration: TimeInterval? = nil
    ) {
        guard let other = clip.songID, BrowserSite.youtubeVideoID(other) == other,
              BrowserSite.youtubeVideoID(clip.videoID) == clip.videoID, clip.videoID != other else { return nil }
        let forward = clip.videoID == videoID && (songID == nil || other == songID)
        let reverse = clip.videoID == songID && other == videoID
        guard forward || reverse else { return nil }

        if let rawType = clip.songVideoType {
            guard let kind = SongVideoKind(youTubeType: rawType) else { return nil }
            if reverse {
                // When reversed, `other` (`clip.songID`) is the wallpaper video, never an art track.
                guard kind.isMovingPicture else { return nil }
            } else {
                // When forward (`.primary` or extension-normalized `.counterpart`), `other` is the paired song.
                guard kind == .artTrack else { return nil }
            }
        }
        if !reverse, clip.direction == .counterpart,
           clip.songVideoType == nil, songID == nil, clip.songSeconds == nil {
            // Require at least one grounding signal (ATV type, known recording ID, or duration)
            // when accepting a counterpart-derived wrapper.
            return nil
        }

        let expected = reverse ? videoDuration : songDuration
        if let actual = clip.songSeconds {
            guard actual.isFinite, actual > 0 else { return nil }
            if let expected, expected > 0, abs(expected - actual) > max(3, expected * 0.02) { return nil }
        }
        let segments = clip.segments.map {
            Segment(video: reverse ? $0.song : $0.video, song: reverse ? $0.video : $0.song, duration: $0.duration)
        }
        func fits(_ end: TimeInterval, _ length: TimeInterval?) -> Bool {
            guard let length, length > 0 else { return true }
            return end <= length + max(3, length * 0.02)
        }
        guard segments.allSatisfy({
            fits($0.song + $0.duration, songDuration) && fits($0.video + $0.duration, videoDuration)
        }) else { return nil }
        self.init(segments: segments)
    }

    /// Audio correlation measures fractions of a second. The noise floor
    /// for recognized words must never erase those offsets.
    public init(audio match: AudioClipMatch, songDuration: TimeInterval, videoDuration: TimeInterval?) {
        let songLeft = songDuration > 0 ? songDuration + min(0, match.offset) : nil
        let videoLeft = videoDuration.flatMap { $0 > 0 ? $0 - max(0, match.offset) : nil }
        self.init(
            offset: match.offset, sharedSeconds: [songLeft, videoLeft].compactMap { $0 }.min(),
            confidence: match.isConfident ? .verified : .pending
        )
    }

    /// Where the clip is when the song is at `song`: inside a shared
    /// stretch, the same moment of it; before the first one, as far before
    /// it in the clip (never before the clip's start); between two or
    /// after the last, the clip runs on from the stretch before.
    public func videoPosition(song: TimeInterval) -> TimeInterval {
        guard let first = segments.first else { return max(0, song) }
        let index = segments.lastIndex { $0.song <= song } ?? 0
        let segment = index == 0 ? first : segments[index]
        let position = max(0, segment.video + (song - segment.song))
        // An edit can cut a stretch of the song out of the video. Hold
        // at the next boundary instead of running past it and jumping back.
        if index + 1 < segments.count { return min(position, segments[index + 1].video) }
        // Past the last shared stretch the clip's own outro is not the
        // song: hold its last shared frame.
        if let last = segments.last, song >= last.song + last.duration {
            return min(position, last.video + last.duration)
        }
        return position
    }

    /// Next point where the mapped picture moves. A video may omit the
    /// beginning, an interlude or the end of the recording.
    public func nextMovingSongPosition(at song: TimeInterval) -> TimeInterval? {
        guard let first = segments.first else { return song }
        if let end = sharedEndSong, song >= end { return nil }
        if song < first.song - first.video { return first.song - first.video }
        let index = segments.lastIndex { $0.song <= song } ?? 0
        if index + 1 < segments.count {
            let next = segments[index + 1]
            if videoPosition(song: song) >= next.video { return next.song }
        }
        return song
    }

    /// Shift every segment by the same measured residual, preserving cuts.
    /// A negative correction may trim the start of the first shared stretch.
    func shifted(by residual: Double) -> SongClipMap? {
        guard isVerified, residual.isFinite, abs(residual) > 0.08 + 1e-9, abs(residual) <= 2 else { return nil }
        var moved = segments
        for index in moved.indices {
            let start = moved[index].video + residual
            let trim = max(0, -start)
            guard trim < moved[index].duration else { return nil }
            moved[index].video = max(0, start)
            moved[index].song += trim
            moved[index].duration -= trim
        }
        return SongClipMap(segments: moved)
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
/// Only verified maps and explicit incompatibilities persist.
public struct SongClipMaps: Sendable {
    /// What is known about one song and clip.
    public enum Known: Equatable, Sendable {
        case map(SongClipMap)
        /// A transient result on write. On read, a confirmed incompatibility.
        case unknown
    }

    private struct Stored: Codable {
        var map: SongClipMap?
        var songDuration: TimeInterval?
    }

    static let lifetime: TimeInterval = 365 * 86_400
    static let unknownLifetime: TimeInterval = 3 * 86_400

    private let cache: CatalogCache
    private let clock: @Sendable () -> Date

    public init(cache: CatalogCache, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.cache = cache
        self.clock = clock
    }

    private static func songKey(_ track: Track) -> String {
        WallpaperSongStore.songKey(title: track.title, artist: track.artist)
    }

    /// Recording identity and video alone identify a clip map when the
    /// playing track's YouTube Music recording ID is known.
    static func recordingKey(recording: String, videoID: String) -> String {
        "clip-map:v6:rec|\(recording)|\(videoID)"
    }

    /// Normalized song key and video without the exact duration, tolerant of
    /// a second or two of drift between providers.
    static func metadataKey(videoID: String, track: Track) -> String {
        "clip-map:v6:meta|\(videoID)|\(songKey(track))"
    }

    /// Legacy exact-length key, still read so maps kept by earlier versions
    /// remain valid.
    static func legacyKey(videoID: String, track: Track) -> String {
        let recording = SongClip.recordingID(track) ?? ""
        return "clip-map:v5:\(recording)|\(videoID)|\(songKey(track))|\(track.duration.rounded())"
    }

    private func read(_ key: String) -> Known? {
        let now = clock()
        guard let stored = cache.value(Stored.self, forKey: key, maxAge: Self.lifetime, now: now) else { return nil }
        if let map = stored.map { return .map(map) }
        return cache.value(Stored.self, forKey: key, maxAge: Self.unknownLifetime, now: now) != nil ? .unknown : nil
    }

    private static func durationMatches(stored: TimeInterval?, current: TimeInterval) -> Bool {
        // An unknown current duration cannot contradict a same-song, same-video
        // map; when both are known allow the same slack as clip validation.
        guard current > 0, let stored, stored > 0 else { return true }
        return abs(stored - current) <= max(3, current * 0.02)
    }

    public func known(videoID: String, track: Track) -> Known? {
        if let recording = SongClip.recordingID(track), !recording.isEmpty {
            if let found = read(Self.recordingKey(recording: recording, videoID: videoID)) {
                return found
            }
            // A recording is known: never fall back to the namesake-only
            // metadata key, which cannot tell another recording apart.
            return read(Self.legacyKey(videoID: videoID, track: track))
        }
        let metaKey = Self.metadataKey(videoID: videoID, track: track)
        let now = clock()
        if let stored = cache.value(Stored.self, forKey: metaKey, maxAge: Self.lifetime, now: now),
           Self.durationMatches(stored: stored.songDuration, current: track.duration) {
            if let map = stored.map { return .map(map) }
            if cache.value(Stored.self, forKey: metaKey, maxAge: Self.unknownLifetime, now: now) != nil { return .unknown }
        }
        return read(Self.legacyKey(videoID: videoID, track: track))
    }

    private func write(_ stored: Stored, videoID: String, track: Track) {
        let recording = SongClip.recordingID(track)
        var wrote = false
        if let recording, !recording.isEmpty {
            cache.store(stored, forKey: Self.recordingKey(recording: recording, videoID: videoID), onDisk: true, now: clock())
            wrote = true
        }
        if track.duration > 0 {
            cache.store(stored, forKey: Self.metadataKey(videoID: videoID, track: track), onDisk: true, now: clock())
            wrote = true
        }
        if !wrote {
            cache.store(stored, forKey: Self.legacyKey(videoID: videoID, track: track), onDisk: true, now: clock())
        }
    }

    public func remember(_ known: Known, videoID: String, track: Track) {
        guard !Task.isCancelled, case .map(let map) = known, map.isVerified else { return }
        write(Stored(map: map, songDuration: track.duration > 0 ? track.duration : nil), videoID: videoID, track: track)
    }

    /// Use only with positive evidence of incompatible recordings. A timeout,
    /// silence or a failed correlation must leave the next attempt free to retry.
    public func rememberIncompatible(videoID: String, track: Track) {
        guard !Task.isCancelled, known(videoID: videoID, track: track) == nil else { return }
        write(Stored(map: nil, songDuration: track.duration > 0 ? track.duration : nil), videoID: videoID, track: track)
    }

    /// Waits for pending disk writes (when the wallpaper stops).
    public func flush() {
        cache.flush()
    }
}
