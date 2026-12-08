import AppKit
import Foundation
import Observation
import PlayerCDemux

/// The native engine behind the SomePlayer protocol: libavformat demux +
/// VideoToolbox + libavcodec dca + AVAudioEngine + Metal (via VideoFrameSink).
///
/// Owns a PlaybackController and mirrors its state onto the observable
/// surface the UI consumes. Persistence (resume + track picks) goes
/// through PlaybackStore (one shared SwiftData container).
@MainActor @Observable public final class NativeSomePlayer: SomePlayer {
  static let shared = NativeSomePlayer()

  /// Persistence goes through the PlayerPersistence seam — the app
  /// injects its SwiftData-backed PlaybackStore; the library never
  /// touches SwiftData itself. Weak: the app owns the store.
  @ObservationIgnored public weak var store: (any PlayerPersistence)?

  private let controller = PlaybackController()

  public private(set) var isPlaying = false
  public private(set) var fileName: String?
  public private(set) var position: Double = 0
  public private(set) var duration: Double = 0
  public private(set) var videoTracks: [MediaTrack] = []
  public private(set) var audioTracks: [MediaTrack] = []
  public private(set) var subtitleTracks: [MediaTrack] = []
  public private(set) var audioTrackID: Int?
  public private(set) var subtitleTrackID: Int?
  public private(set) var chapters: [PlayerChapter] = []
  public var errorMessage: String?

  /// True while playback is paused because the file is still being
  /// downloaded (a downloader reserved space then writes it progressively).
  /// The demux hit a premature end; the engine is observing the file and
  /// will retry automatically when it is updated (throttled to once every
  /// 2 s). Drives the red "Waiting" badge in the top-leading corner.
  public private(set) var isWaitingForFileUpdate = false

  /// Dialogue-enhancement mode. The app restores the saved value on launch;
  /// the setter routes to the controller (parameter-only while playing,
  /// stashed until setup when idle). Observed so menu UI updates live.
  public var enhancementMode: AudioEnhancementMode = .original {
    didSet {
      guard enhancementMode != oldValue else { return }
      controller.setEnhancementMode(enhancementMode)
    }
  }

  /// Loudness normalization; restored by the app like the mode.
  public var normalizesLoudness = false {
    didSet {
      guard normalizesLoudness != oldValue else { return }
      controller.setNormalizesLoudness(normalizesLoudness)
    }
  }

  @ObservationIgnored private var currentFilePath: String?
  /// The URL whose sandbox file access we hold open (user-selected files
  /// delivered via fileImporter/Open With are security-scoped). Kept for
  /// the whole playback because the demuxer opens the fd on its own queue
  /// and reads it asynchronously; released on stop/error. No-op (returns
  /// false) outside the sandbox.
  @ObservationIgnored private var scopedURL: URL?
  @ObservationIgnored private var pendingResumePosition: Double?
  @ObservationIgnored private var pendingAudioPick: PlayerTrackPick?
  @ObservationIgnored private var pendingSubPick: PlayerTrackPick?
  @ObservationIgnored private var lastAutosave = Date.distantPast
  @ObservationIgnored private var positionTimer: Timer?
  @ObservationIgnored private var terminationObserver: NSObjectProtocol?

  /// Held while media is actually playing to stop the OS from dimming the
  /// display / sleeping the system during playback (standard video-player
  /// behavior). Released on pause/stop/EOF; re-acquired on resume.
  @ObservationIgnored private var playbackActivity: NSObjectProtocol?

  // MARK: - File-update wait (playing a still-downloading file)

  /// Position to resume from once the file has grown, while
  /// `isWaitingForFileUpdate` is true. Captured at the premature end.
  @ObservationIgnored private var waitingResumePosition: Double?
  /// 2 s repeating timer that stats the file and retries when it changes.
  @ObservationIgnored private var fileUpdateTimer: Timer?
  /// Last seen (size, mtime) of the file, so a tick only fires on a real
  /// update — the throttle (one retry per 2 s) the requirement asks for.
  @ObservationIgnored private var lastFileSignature: FileSignature?
  /// The URL being played/waited on, kept so a retry re-opens the same
  /// security-scoped file without losing the grant.
  @ObservationIgnored private var currentFileURL: URL?

  /// Identifies the newest open request. Opens are async and several can be
  /// in flight (Next pressed twice, a file-update retry racing a user open);
  /// a request that is no longer the newest when its probe returns is
  /// discarded instead of applying its file name, tracks and resume seek on
  /// top of the newer file.
  @ObservationIgnored private var openToken: UInt64 = 0

  /// Reported state machine. The controller drives the coarse states; the
  /// finer ones (buffering/seeking/ended) are derived here until the
  /// controller exposes its own transitions.
  public private(set) var state: PlaybackState = .idle

  /// Active subtitle cue at the current position (for the Metal overlay).
  public var activeSubtitleCue: String? { controller.subtitleCue(at: position)?.text }

  public init() {
    controller.configure(
      onStateChange: { [weak self] in self?.refreshFromController() },
      onPartialEnd: { [weak self] position, wasError in
        self?.handlePartialEnd(position: position, wasError: wasError)
      })
    terminationObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.willTerminateNotification, object: nil, queue: .main
    ) { [weak self] _ in MainActor.assumeIsolated { self?.saveCurrentPosition() } }
  }

  // MARK: - Transport

  public func open(_ url: URL) async throws {
    try await openInternal(url, resumeOverride: nil)
  }

  /// Shared open path. `resumeOverride`, when non-nil, resumes at exactly
  /// that position instead of consulting the store (used by the file-update
  /// wait retry). Opening a new (different) file cancels any in-flight wait.
  private func openInternal(_ url: URL, resumeOverride: Double?) async throws {
    openToken &+= 1
    let token = openToken
    stopWaitingForFileUpdate()
    if resumeOverride == nil { saveCurrentPosition() }
    // Hold/replace the sandbox grant (security-scoped URL) for the file's
    // whole lifetime; the demuxer reads from the fd asynchronously. Reuse
    // the existing grant when retrying the SAME file (so the wait keeps its
    // scoped access across the retry) instead of double-acquiring.
    currentFileURL = url.standardizedFileURL
    // Compare the standardized path so a retry on the SAME file (the wait
    // flow) reuses the grant we still hold. Comparing raw URLs would treat
    // /tmp/... vs /private/tmp/... (standardized) as different files and
    // needlessly drop + re-acquire the security-scoped access.
    if scopedURL?.standardizedFileURL != currentFileURL {
      releaseScopedAccess()
      if url.startAccessingSecurityScopedResource() { scopedURL = url }
    }
    state = .opening
    isWaitingForFileUpdate = false
    do {
      let info = try await controller.open(url)
      // A newer open (or a stop) superseded this one while it was probing;
      // the controller already belongs to it.
      guard token == openToken else { return }
      currentFilePath = url.standardizedFileURL.path
      fileName = url.lastPathComponent
      duration = info.duration ?? 0
      // Load remembered selections BEFORE mapping tracks: applyPendingTrackPicks
      // runs at the end of mapTracks, so the picks must be set by then. They
      // were previously loaded after mapTracks, so a stored audio pick and the
      // subtitles-off preference were silently discarded — every open (and most
      // visibly the partial-download retry) fell back to the container's default
      // audio and the first subtitle track.
      pendingResumePosition = resumeOverride ?? store?.resumePosition(for: currentFilePath ?? "")
      pendingAudioPick = store?.latestTrackPick(kind: "audio")
      pendingSubPick = store?.latestTrackPick(kind: "sub")
      mapTracks(info.allTracks, activeAudioID: info.audio?.id)
      chapters = info.chapters.map { PlayerChapter(title: $0.title, startTime: $0.startTime) }
      state = .ready
      // Persist a security-scoped bookmark so the file can be reopened
      // from the Recent list (a bare path outside the container is
      // unreadable to the sandbox).
      if let scopedURL, let filePath = currentFilePath,
        let bookmark = try? scopedURL.bookmarkData(
          options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
      {
        store?.storeBookmark(path: filePath, bookmark: bookmark)
      }
      startPositionTimer()
      controller.play()
      applyPendingResume()
    } catch {
      guard token == openToken else { return }
      // A file being downloaded may not be probe-able yet (the container
      // header is not fully written). If the file is still an active file on
      // disk, wait for it to grow rather than surfacing a hard error;
      // otherwise (a genuinely unplayable/static file) fail as usual. An
      // unsupported codec is definitive — the header that names it is already
      // on disk — so it always fails (a freshly downloaded AAC file used to
      // sit on "Waiting" forever).
      if !Self.isDefinitiveOpenFailure(error),
        fileIsRecentlyActive(currentFileURL?.path ?? url.path)
      {
        beginWaitingForFileUpdate(at: resumeOverride ?? 0)
      } else {
        releaseScopedAccess()
        state = .failed
        errorMessage = nativeErrorString(error)
      }
    }
  }

  public func play() { controller.play() }

  public func pause() {
    controller.pause()
    saveCurrentPosition()
  }

  public func seek(to seconds: Double, exact: Bool) { issueSeek(to: seconds, exact: exact) }

  public func seekRelative(_ seconds: Double) { issueSeek(to: max(0, position + seconds)) }

  /// Chapter skipping: seeks to the nearest chapter boundary after
  /// (direction > 0) or before (direction < 0) the current position.
  /// No-op when the file has no chapters. Plain (keyframe) seek — the
  /// chapter boundary is a keyframe for these files, so playback lands
  /// exactly there.
  public func skipChapter(_ direction: Int) {
    guard !chapters.isEmpty, direction != 0 else { return }
    let pos = position
    if direction > 0 {
      guard let next = chapters.first(where: { $0.startTime > pos + 1.0 }) else { return }
      issueSeek(to: next.startTime)
    } else {
      guard let prev = chapters.last(where: { $0.startTime < pos - 1.0 }) else { return }
      issueSeek(to: prev.startTime)
    }
  }

  // MARK: - Media keys (Next / Previous track in directory)

  /// Next media key: advance to the next supported file in the current
  /// file's directory. `advanceTrack(direction: 1)`.
  public func nextTrack() { advanceTrack(direction: 1) }

  /// Previous media key: go back to the previous supported file in the
  /// current file's directory. `advanceTrack(direction: -1)`.
  public func previousTrack() { advanceTrack(direction: -1) }

  /// File extensions the engine can open: the vendored FFmpeg build has the
  /// Matroska and MP4/QuickTime demuxers. Shared with the app (document types,
  /// file importer, drag & drop) and used to pick siblings for the
  /// Next/Previous media keys.
  public static var supportedFileExtensions: Set<String> { MediaFiles.supportedExtensions }

  public static func isSupportedFile(_ url: URL) -> Bool { MediaFiles.isSupported(url) }

  /// Moves to the next/previous sibling of the current file (sorted by
  /// filename, localized, wrapping around). The sibling is opened through
  /// the normal `openInternal` path so the sandbox grant, resume policy and
  /// track picks all behave exactly as if the user had opened it. No-op when
  /// nothing is open or the directory holds ≤ 1 playable file. Enumerating
  /// the directory requires read access to it; under the App Sandbox that is
  /// granted only when the folder is itself accessible to the app (see
  /// NowPlayingController notes).
  private func advanceTrack(direction: Int) {
    guard let current = currentFileURL else { return }
    let dir = current.deletingLastPathComponent()
    let files: [URL]
    do {
      files = try MediaFiles.siblings(of: current)
    } catch {
      NSLog("[Native] next/previous: cannot enumerate %@ — %@", dir.path, error.localizedDescription)
      return
    }
    guard files.count > 1,
      let idx = files.firstIndex(where: { $0.standardizedFileURL == current.standardizedFileURL })
    else {
      return
    }
    let target = files[((idx + direction) % files.count + files.count) % files.count]
    NSLog("[Native] media key %@ -> %@", direction > 0 ? "next" : "previous", target.lastPathComponent)
    Task { [weak self] in
      do {
        try await self?.openInternal(target, resumeOverride: nil)
      } catch {
        self?.errorMessage = String(localized: "Could not open \(target.lastPathComponent).")
      }
    }
  }

  /// Single funnel for every seek (arrow-arrow, slider scrub, chapter skip,
  /// seekRelative). Submits to the controller AND, while paused, pushes the
  /// target onto the observed `position`: `refreshFromController` early-
  /// returns when not playing and the position timer is stopped, so without
  /// this the UI timeline would freeze at the pre-seek value even though the
  /// engine seeked — a pause-time seek would appear to "not change the
  /// timeline." While playing the 5 Hz poll corrects `position` next tick.
  private func issueSeek(to seconds: Double, exact: Bool = true) {
    let clamped = duration > 0 ? min(max(seconds, 0), duration) : max(seconds, 0)
    // Waiting for a download to grow, the pipeline is stopped: the seek moves the point the retry resumes from (a
    // scrub that ran past the downloaded part used to be dropped, and playback carried on where the data ended).
    if isWaitingForFileUpdate {
      waitingResumePosition = clamped
      position = clamped
      return
    }
    controller.seek(to: clamped, exact: exact)
    if !isPlaying, duration > 0, clamped != position { position = clamped }
  }

  public func stop() {
    openToken &+= 1  // an open still probing must not resurrect the file
    saveCurrentPosition()
    stopWaitingForFileUpdate()
    controller.stop()
    releaseScopedAccess()
    positionTimer?.invalidate()
    positionTimer = nil
    fileName = nil
    currentFilePath = nil
    currentFileURL = nil
    position = 0
    duration = 0
    isPlaying = false
    videoTracks = []
    audioTracks = []
    subtitleTracks = []
    audioTrackID = nil
    subtitleTrackID = nil
    chapters = []
    updateDisplaySleepPrevention()
    state = .idle
  }

  /// Drops the sandbox grant for the current file, if we held one.
  private func releaseScopedAccess() {
    scopedURL?.stopAccessingSecurityScopedResource()
    scopedURL = nil
  }

  /// Registers the Metal view as the frame sink (called by NativeVideoView
  /// on make/update). The controller pushes decoded frames here on MainActor.
  public func registerSink(_ sink: any VideoFrameSink) { controller.addSink(sink) }

  public func selectAudioTrack(_ id: Int) {
    guard let track = audioTracks.first(where: { $0.id == id }) else { return }
    guard track.isPlayable else {
      errorMessage = String(localized: "Unsupported audio codec: \(track.codec ?? "unknown")")
      return
    }
    audioTrackID = id
    pendingAudioPick = nil
    store?.storeTrackPick(
      kind: "audio", lang: track.language, title: track.title, trackID: id, isOff: false)
    // Native: the id IS the stream index — switch the pipeline.
    controller.selectAudioTrack(streamIndex: id)
  }

  public func selectSubtitleTrack(_ id: Int?) {
    if let id, let track = subtitleTracks.first(where: { $0.id == id }), !track.isPlayable {
      errorMessage = String(localized: "Unsupported subtitle format: \(track.codec ?? "unknown")")
      return
    }
    subtitleTrackID = id
    pendingSubPick = nil
    if let id, let track = subtitleTracks.first(where: { $0.id == id }) {
      store?.storeTrackPick(
        kind: "sub", lang: track.language, title: track.title, trackID: id, isOff: false)
    } else {
      store?.storeTrackPick(kind: "sub", lang: nil, title: nil, trackID: 0, isOff: true)
    }
    // Native: nil = subtitles off, id = subtitle stream index.
    controller.selectSubtitleTrack(streamIndex: id)
  }

  // MARK: - Track mapping (NativeTrackInfo -> MediaTrack)

  /// `activeAudioID` is the stream the engine actually opened; the visible
  /// selection starts from it (the selection used to carry over from the
  /// previous file and to name the default-flagged track even when the engine
  /// was playing a different one). Subtitles always start off.
  private func mapTracks(_ tracks: [NativeTrackInfo], activeAudioID: Int?) {
    videoTracks = []
    audioTracks = []
    subtitleTracks = []
    for t in tracks {
      let kind: MediaTrack.Kind
      let playable: Bool
      switch t.type {
      case MEDIA_TRACK_TYPE_VIDEO.rawValue:
        kind = .video
        playable = true
      case MEDIA_TRACK_TYPE_AUDIO.rawValue:
        kind = .audio
        playable = PlaybackController.isSupportedAudioCodec(t.codecName)
      case MEDIA_TRACK_TYPE_SUBTITLE.rawValue:
        kind = .subtitle
        playable = PlaybackController.isSupportedSubtitleCodec(t.codecName)
      default: continue
      }
      let mt = MediaTrack(
        id: t.id, kind: kind, codec: t.codecName, language: t.language, title: t.title,
        channelCount: t.channelCount > 0 ? t.channelCount : nil,
        sampleRate: t.sampleRate > 0 ? t.sampleRate : nil, isDefault: t.isDefault,
        isForced: t.isForced, isPlayable: playable)
      switch kind {
      case .video: videoTracks.append(mt)
      case .audio: audioTracks.append(mt)
      case .subtitle: subtitleTracks.append(mt)
      }
    }
    audioTrackID = activeAudioID
    subtitleTrackID = nil
    applyPendingTrackPicks()
  }

  // MARK: - Resume + picks

  private func applyPendingResume() {
    guard let resume = pendingResumePosition, duration > 0 else {
      pendingResumePosition = nil
      return
    }
    pendingResumePosition = nil
    let target = min(resume, duration)
    position = target
    controller.seek(to: target)
  }

  private func applyPendingTrackPicks() {
    // Audio: the controller already plays the default stream on open; a
    // stored pick switches to the matched stream.
    if let pick = pendingAudioPick {
      if let id = matchTrack(pick, in: audioTracks.filter(\.isPlayable)), id != audioTrackID {
        audioTrackID = id
        controller.selectAudioTrack(streamIndex: id)
      }
      pendingAudioPick = nil
    }
    if let pick = pendingSubPick {
      if pick.isOff {
        subtitleTrackID = nil
        controller.selectSubtitleTrack(streamIndex: nil)
      } else if let id = matchTrack(pick, in: subtitleTracks.filter(\.isPlayable)) {
        subtitleTrackID = id
        controller.selectSubtitleTrack(streamIndex: id)
      }
      pendingSubPick = nil
    }
  }

  private func matchTrack(_ pick: PlayerTrackPick, in tracks: [MediaTrack]) -> Int? {
    if let lang = pick.lang, let title = pick.title,
      let t = tracks.first(where: { $0.language == lang && $0.title == title })
    {
      return t.id
    }
    if let lang = pick.lang, let t = tracks.first(where: { $0.language == lang }) { return t.id }
    if let title = pick.title, let t = tracks.first(where: { $0.title == title }) { return t.id }
    return nil
  }

  // MARK: - Polling + persistence

  private func startPositionTimer() {
    positionTimer?.invalidate()
    let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
      guard let self else { return }
      Task { @MainActor in self.refreshFromController() }
    }
    timer.tolerance = 0.05
    RunLoop.main.add(timer, forMode: .common)
    positionTimer = timer
  }

  /// The position clock cannot move while paused/ended, so every 5 Hz
  /// firing is pure overhead (runloop wake + Task hop to main). Kill the
  /// timer when playback stops; the controller's state-change callback
  /// (refreshFromController) restarts it on resume.
  private func stopPositionTimer() {
    positionTimer?.invalidate()
    positionTimer = nil
  }

  /// Pulls current clock/metrics from the controller (pipeline-safe getters).
  ///
  /// Paused-CPU guard: a 5 Hz timer writing the same frozen position while
  /// PAUSED re-rendered its readers (TimelineBar, sliders, AttributeGraph
  /// diffing): measured ~5-9% CPU. Write only actual changes; while paused
  /// nothing can change except isPlaying (handled by state-change callbacks).
  private func refreshFromController() {
    let nowPlaying = controller.isPlaying
    let wasPlaying = isPlaying
    if nowPlaying != isPlaying {
      isPlaying = nowPlaying
      updateDisplaySleepPrevention()
      if nowPlaying { startPositionTimer() } else { stopPositionTimer() }
    }
    updateState()
    // A refused/failed switch leaves the engine on another stream; show that.
    if currentFilePath != nil, let active = controller.activeAudioStreamIndex,
      active != audioTrackID
    {
      audioTrackID = active
    }
    // Once more as playback stops: a seek right before a pause has no later tick to show its target.
    guard nowPlaying || wasPlaying else { return }
    let clock = controller.currentClockSafe()
    if clock >= 0 {
      let newPosition = duration > 0 ? min(clock, duration) : clock
      if newPosition != position { position = newPosition }
    }
    autosavePosition()
  }

  /// Derives the fine-grained states from the controller once a file is
  /// loaded. opening/failed/idle are owned by the open/stop paths.
  private func updateState() {
    guard currentFilePath != nil, state != .opening, state != .failed, !isWaitingForFileUpdate
    else { return }
    let next: PlaybackState
    if controller.isEnded {
      next = .ended
    } else if controller.isPlaying {
      next = .playing
    } else if controller.isPaused {
      next = .paused
    } else {
      next = .ready
    }
    if next != state { state = next }
  }

  /// Keeps the display awake (and the system from sleeping) while media is
  /// actually playing, and releases it the moment playback stops — pause,
  /// stop, EOF, error. The activity is re-acquired automatically when
  /// playback resumes (refreshFromController runs on every state change).
  private func updateDisplaySleepPrevention() {
    if isPlaying, playbackActivity == nil {
      playbackActivity = ProcessInfo.processInfo.beginActivity(
        options: [.userInitiated, .idleDisplaySleepDisabled, .idleSystemSleepDisabled],
        reason: "Playing video")
      NSLog("[Native] display sleep prevention ON")
    } else if !isPlaying, let activity = playbackActivity {
      ProcessInfo.processInfo.endActivity(activity)
      playbackActivity = nil
      NSLog("[Native] display sleep prevention OFF")
    }
  }

  private func autosavePosition() {
    guard isPlaying, position > 0 else { return }
    guard Date.now.timeIntervalSince(lastAutosave) >= 5 else { return }
    lastAutosave = .now
    saveCurrentPosition()
  }

  func saveCurrentPosition() {
    guard let path = currentFilePath, position > 0 else { return }
    store?.saveCurrentPosition(path: path, position: position, duration: duration)
    // Diagnostic evidence for headless verification: under App Sandbox
    // the store lives in a container the CLI cannot read, so the app
    // reports its own saves (macos-native-playback skill recipe).
    NSLog("[Native] saved position %.3f/%.3f s", position, duration)
  }

  // MARK: - File-update wait (partial / corrupted playback retry)

  /// Called on MainActor when the pipeline detected a partial end — a clean
  /// EOF short of the declared duration, or a read error — i.e. a file still
  /// being downloaded. Decides whether to wait for the file to grow (the
  /// flow behind the "Waiting" badge) or surface a hard error.
  private func handlePartialEnd(position: Double, wasError: Bool) {
    // A read error could be a genuinely corrupt stream; only wait for an
    // update if the file is still being actively written. A clean EOF short
    // of the duration is always an incomplete download → wait regardless.
    if wasError, !fileIsRecentlyActive(currentFileURL?.path ?? currentFilePath ?? "") {
      state = .failed
      errorMessage = String(localized: "Playback was interrupted by a read error.")
      return
    }
    beginWaitingForFileUpdate(at: position)
  }

  /// Enters the wait-for-file-update flow: keeps the last frame on screen and
  /// the file's scoped access held, publishes the Waiting flag, and starts a
  /// 2 s throttled observer that retries playback when the file changes.
  private func beginWaitingForFileUpdate(at position: Double) {
    guard let url = currentFileURL else { return }
    isWaitingForFileUpdate = true
    state = .buffering
    waitingResumePosition = max(0, position)
    // The stopped pipeline reports 0: keep the timeline where playback waits.
    self.position = max(0, position)
    lastFileSignature = fileSignature(of: url)
    startFileUpdateTimer()
    NSLog("[Native] waiting for file update at %.3f", position)
  }

  private func startFileUpdateTimer() {
    fileUpdateTimer?.invalidate()
    let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.checkFileForUpdate() }
    }
    timer.tolerance = 1.0
    RunLoop.main.add(timer, forMode: .common)
    fileUpdateTimer = timer
  }

  /// One 2 s tick: if the file on disk changed since the last check, retry
  /// playback from the preserved position. No change → keep waiting.
  private func checkFileForUpdate() {
    guard isWaitingForFileUpdate, let url = currentFileURL else { return }
    guard let last = lastFileSignature, let current = fileSignature(of: url) else { return }
    guard current != last else { return }
    lastFileSignature = current
    let resume = waitingResumePosition ?? 0
    stopWaitingForFileUpdate()
    NSLog("[Native] file updated — retrying playback at %.3f", resume)
    Task { [weak self] in
      do {
        try await self?.openInternal(url, resumeOverride: resume)
      } catch {
        // Still not playable (partial data); go back to waiting.
        self?.beginWaitingForFileUpdate(at: resume)
      }
    }
  }

  /// Cancels any in-flight file-update wait (opening/stopping a file, or a
  /// successful retry). Idempotent. Keeps the last frame; only the Waiting
  /// flag + timer are torn down.
  private func stopWaitingForFileUpdate() {
    isWaitingForFileUpdate = false
    waitingResumePosition = nil
    lastFileSignature = nil
    fileUpdateTimer?.invalidate()
    fileUpdateTimer = nil
  }

  /// (size, mtime) signature of the file, or nil when it is gone/unreadable.
  /// mtime is the key growth signal: downloaders that reserve space then
  /// write keep `size` constant while mtime moves as content lands.
  private func fileSignature(of url: URL) -> FileSignature? {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
      return nil
    }
    let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
    return FileSignature(size: size, mtime: attrs[.modificationDate] as? Date)
  }

  /// True when the file was modified within the last 30 s — i.e. a downloader
  /// is actively writing it (vs a static, genuinely corrupt file). Used to
  /// avoid waiting forever on a file that will never grow.
  private func fileIsRecentlyActive(_ path: String) -> Bool {
    guard !path.isEmpty,
      let attrs = try? FileManager.default.attributesOfItem(atPath: path),
      let mtime = attrs[.modificationDate] as? Date
    else { return false }
    return Date.now.timeIntervalSince(mtime) < 30
  }

  /// Open failures that cannot be cured by the file growing.
  private static func isDefinitiveOpenFailure(_ error: Error) -> Bool {
    switch error {
    case NativePlayerError.unsupportedVideoCodec, NativePlayerError.unsupportedAudioCodec:
      return true
    default: return false
    }
  }

  private func nativeErrorString(_ error: Error) -> String {
    switch error {
    case NativePlayerError.unsupportedVideoCodec(let c): return String(localized: "Unsupported video codec: \(c)")
    case NativePlayerError.unsupportedAudioCodec(let c): return String(localized: "Unsupported audio codec: \(c)")
    case NativePlayerError.cannotOpen: return String(localized: "Could not open the file.")
    case NativePlayerError.videoDecoderFailed: return String(localized: "Video decoder failed to start.")
    case NativePlayerError.audioDecoderFailed: return String(localized: "Audio decoder failed to start.")
    case NativePlayerError.outputDeviceFailed: return String(localized: "Audio output device failed.")
    case NativePlayerError.seekFailed: return String(localized: "Seek failed.")
    default: return error.localizedDescription
    }
  }

  // MARK: - Protocol surface passthroughs

  public var currentTime: Double { position }
  public var volume: Double { 100 }
  public var isMuted: Bool { false }

  nonisolated deinit {
    // A @MainActor class's deinit is nonisolated; the engine is always
    // created and torn down on the main actor (the app owns it for the
    // process lifetime), so assume isolation for the cleanup.
    MainActor.assumeIsolated {
      controller.stop()
      if let activity = playbackActivity {
        ProcessInfo.processInfo.endActivity(activity)
        playbackActivity = nil
      }
    }
  }
}

/// A file's (size, modificationDate) snapshot, used to detect a
/// still-downloading file for the partial-playback retry. Downloaders that
/// reserve space then write keep `size` fixed while `mtime` moves as content
/// is written — so `mtime` is the primary update signal; size is a cheap
/// extra field that catches the non-reserved, streamed-append case too.
private struct FileSignature: Equatable {
  let size: Int64
  let mtime: Date?
}
