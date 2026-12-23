import Foundation

/// Speech or silence in the newest audio, on the audio clock: seconds of audio from the
/// start of the stream, the clock the recognizer's results use too.
public struct VoiceActivity: Hashable, Sendable {
    /// Audio processed so far.
    public var through: Double
    /// Where the newest speech ended (`through` while it goes on); nil before any speech.
    public var speechEnd: Double?

    public init(through: Double, speechEnd: Double?) {
        self.through = through
        self.speechEnd = speechEnd
    }

    /// True while the newest audio is speech.
    public var speaking: Bool { speechEnd.map { through - $0 < 0.0005 } ?? false }

    /// Silence since the newest speech, in ms: 0 while speaking, nil before any speech.
    public var silenceMs: Int? {
        speechEnd.map { Int(((through - $0) * 1000).rounded()) }
    }
}

/// A small voice-activity detector on raw microphone samples: it says when speech
/// stopped, without waiting for the recognizer. Pure: samples in, `VoiceActivity` out.
///
/// The audio is cut into frames of `frameMs`. A frame is loud when its level is
/// `thresholdDB` above a running noise floor and above `minimumDB`. The floor follows the
/// quietest frames at once and rises slowly through frames that are not loud, so steady
/// background noise sets it. Loud audio that stays within `steadyRangeDB` for `steadyMs`
/// (a fan, a hum: speech always rises and falls between syllables) becomes the new floor.
/// After a silence of `onsetGapMs`, speech starts again only with `onsetMs` of loud
/// frames in a row, so a click does not restart the silence; inside speech every loud
/// frame counts. Nothing is stored but levels.
public struct VoiceActivityDetector: Sendable {
    public struct Settings: Hashable, Sendable {
        public var frameMs: Int
        /// How far above the noise floor a frame must be to count as speech.
        public var thresholdDB: Double
        /// Quieter frames are never speech (dBFS).
        public var minimumDB: Double
        /// Loud audio needed, in a row, to start speech after a silence.
        public var onsetMs: Int
        /// The silence after which `onsetMs` applies again.
        public var onsetGapMs: Int
        /// Loud audio this long that stays within `steadyRangeDB` is noise.
        public var steadyMs: Int
        public var steadyRangeDB: Double

        public init(frameMs: Int = 10, thresholdDB: Double = 10, minimumDB: Double = -62, onsetMs: Int = 30, onsetGapMs: Int = 150,
                    steadyMs: Int = 1000, steadyRangeDB: Double = 6) {
            self.frameMs = frameMs
            self.thresholdDB = thresholdDB
            self.minimumDB = minimumDB
            self.onsetMs = onsetMs
            self.onsetGapMs = onsetGapMs
            self.steadyMs = steadyMs
            self.steadyRangeDB = steadyRangeDB
        }
    }

    public let settings: Settings
    /// The running noise floor (dBFS); nil before the first frame.
    public private(set) var noiseFloorDB: Double?

    private var sampleRate = 0.0
    private var frameLength = 0
    /// Samples of the frame in progress.
    private var partialSum: Double = 0
    private var partialCount = 0
    /// Frames finished so far.
    private var frames = 0
    private var speechEndFrame: Int?
    /// Loud frames in a row (for the onset), and the recent levels while loud (for the steady rule).
    private var loudRun = 0
    private var steady: [Double] = []
    /// `speechEndFrame` when the current run of loud frames began (restored if it was noise).
    private var speechEndBeforeRun: Int?

    public init(settings: Settings = Settings()) {
        self.settings = settings
    }

    /// Adds samples (one channel, -1...1). A new sample rate starts a new stream.
    public mutating func process(_ samples: UnsafeBufferPointer<Float>, sampleRate rate: Double) -> VoiceActivity {
        if rate != sampleRate { self = VoiceActivityDetector(settings: settings, sampleRate: rate) }
        guard frameLength > 0 else { return activity }
        for s in samples {
            let v = Double(s.isFinite ? s : 0)
            partialSum += v * v
            partialCount += 1
            if partialCount == frameLength {
                frame(level: 10 * log10(partialSum / Double(frameLength) + 1e-12))
                partialSum = 0
                partialCount = 0
            }
        }
        return activity
    }

    /// The newest state, on the audio clock.
    public var activity: VoiceActivity {
        guard sampleRate > 0 else { return VoiceActivity(through: 0, speechEnd: nil) }
        let through = (Double(frames * frameLength) + Double(partialCount)) / sampleRate
        let end = speechEndFrame.map { Double($0 * frameLength) / sampleRate }
        // While the newest frame is speech, speech goes on through the samples after it.
        if let e = speechEndFrame, e == frames { return VoiceActivity(through: through, speechEnd: through) }
        return VoiceActivity(through: through, speechEnd: end)
    }

    private init(settings: Settings, sampleRate: Double) {
        self.settings = settings
        self.sampleRate = sampleRate
        frameLength = max(1, Int((sampleRate * Double(settings.frameMs) / 1000).rounded()))
    }

    private mutating func frame(level: Double) {
        frames += 1
        let floor = noiseFloorDB ?? min(level, settings.minimumDB + settings.thresholdDB)
        let loud = level > max(floor + settings.thresholdDB, settings.minimumDB)
        if loud {
            if steady.isEmpty { speechEndBeforeRun = speechEndFrame }
            loudRun += 1
            steady.append(level)
            let window = max(1, settings.steadyMs / settings.frameMs)
            if steady.count > window { steady.removeFirst(steady.count - window) }
            if steady.count == window, let lo = steady.min(), let hi = steady.max(), hi - lo <= settings.steadyRangeDB {
                // Steady loud audio is noise: it becomes the floor, and it was not speech.
                noiseFloorDB = hi
                steady.removeAll()
                loudRun = 0
                speechEndFrame = speechEndBeforeRun
                return
            }
            let inSpeech = speechEndFrame.map { (frames - 1 - $0) * settings.frameMs < settings.onsetGapMs } ?? false
            if inSpeech || loudRun * settings.frameMs >= settings.onsetMs { speechEndFrame = frames }
            noiseFloorDB = floor
        } else {
            loudRun = 0
            steady.removeAll()
            // Falls to quieter frames at once, rises slowly through the rest.
            noiseFloorDB = level < floor ? floor + (level - floor) * 0.5 : floor + (level - floor) * 0.02
        }
    }
}
