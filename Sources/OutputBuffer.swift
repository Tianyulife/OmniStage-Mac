enum OutputBuffer {
    static let defaultPlaybackMS = 10
    static let defaultFrames = 64
    static let options = [32, 64, 128, 256, 512]
    static func restored(_ frames: Int) -> Int {
        options.contains(frames) ? frames : defaultFrames
    }
}
